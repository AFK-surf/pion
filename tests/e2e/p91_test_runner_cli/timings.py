#!/usr/bin/env python3
"""E2E regression tests for `pionc test --timings` (SPEC.md §5.3)."""
import json
import os
import shutil
import subprocess
import sys
import tempfile

PIONC = os.path.abspath(sys.argv[1])


def run_cmd(args, env=None, cwd=None):
    return subprocess.run(
        [PIONC] + args,
        capture_output=True,
        text=True,
        env=env,
        cwd=cwd,
    )


def main():
    td = tempfile.mkdtemp(prefix="pion_test_timings_")
    try:
        cas = os.path.join(td, "cas")
        os.makedirs(cas, exist_ok=True)
        env = dict(os.environ, PION_CACHE_DIR=cas)
        env.pop("PION_CAS_TRACE", None)
        env.pop("PION_TEST_ISOLATE", None)

        # 1. Mutual exclusion: --timings and --no-run
        for extra in ([], ["--json"]):
            p = run_cmd(["test", "--timings", "--no-run"] + extra, env=env)
            assert p.returncode == 1, (extra, p.returncode, p.stdout, p.stderr)
            if "--json" in extra:
                d = json.loads(p.stdout)
                assert d["ok"] is False and "--timings and --no-run are mutually exclusive" in d["error"], d
            else:
                assert "--timings and --no-run are mutually exclusive" in p.stderr, p.stderr

        # Build a 2-package workspace:
        #   fast_pkg: 3 fast tests + 1 slow test (sleep_ms(30))
        #   side_pkg: 2 fast tests
        ws = os.path.join(td, "ws")
        os.makedirs(os.path.join(ws, "fast_pkg", "src"), exist_ok=True)
        os.makedirs(os.path.join(ws, "side_pkg", "src"), exist_ok=True)
        with open(os.path.join(ws, "pion.toml"), "w") as f:
            f.write('[workspace]\nmembers = ["fast_pkg", "side_pkg"]\n')
        with open(os.path.join(ws, "fast_pkg", "pion.toml"), "w") as f:
            f.write('[package]\nname = "fast_pkg"\nversion = "0.1.0"\n')
        with open(os.path.join(ws, "fast_pkg", "src", "lib.pion"), "w") as f:
            f.write(
                'test "fast_a" {\n'
                '  let mut s = 0\n'
                '  let mut i = 0\n'
                '  while i < 100 { s = s + i; i = i + 1 }\n'
                '  debug_assert(s == 4950, "sum")\n'
                '}\n'
                'test "slow_sleep" (w : World) {\n'
                '  sleep_ms(w, 30)\n'
                '  debug_assert(1 + 1 == 2, "ok")\n'
                '}\n'
                'test "fast_b" {\n'
                '  debug_assert(2 * 3 == 6, "ok")\n'
                '}\n'
                'test "fast_c" {\n'
                '  debug_assert(10 - 4 == 6, "ok")\n'
                '}\n'
            )
        with open(os.path.join(ws, "side_pkg", "pion.toml"), "w") as f:
            f.write('[package]\nname = "side_pkg"\nversion = "0.1.0"\n')
        with open(os.path.join(ws, "side_pkg", "src", "lib.pion"), "w") as f:
            f.write(
                'test "side_one" {\n'
                '  debug_assert(7 == 7, "ok")\n'
                '}\n'
                'test "side_two" {\n'
                '  debug_assert(8 == 8, "ok")\n'
                '}\n'
            )

        # 2. Untimed determinism (--jobs 1 vs --jobs 4) and CAS warming for shared testbin
        p_j1 = run_cmd(["test", "--json", "--jobs", "1", ws], env=env)
        assert p_j1.returncode == 0, (p_j1.returncode, p_j1.stdout, p_j1.stderr)
        p_j4 = run_cmd(["test", "--json", "--jobs", "4", ws], env=env)
        assert p_j4.returncode == 0, (p_j4.returncode, p_j4.stdout, p_j4.stderr)
        assert p_j1.stdout == p_j4.stdout, ("untimed --json differed across --jobs", p_j1.stdout, p_j4.stdout)
        assert "duration_us" not in p_j1.stdout and "timings" not in p_j1.stdout, p_j1.stdout

        # 3. CAS sharing: warm `pionc test --timings` after untimed `pionc test` must build 0 bins
        env_trace = dict(env, PION_CAS_TRACE="1")
        p_warm = run_cmd(["test", "--timings", ws], env=env_trace)
        assert p_warm.returncode == 0, (p_warm.returncode, p_warm.stdout, p_warm.stderr)
        assert "bins built=0" in p_warm.stderr, ("expected 0 rebuilds on warm --timings", p_warm.stderr)
        txt = p_warm.stdout.replace("\r\n", "\n")
        assert "test fast_pkg::slow_sleep ... ok (" in txt, txt
        assert "timings: build=" in txt and " run=" in txt and " tests=" in txt, txt
        assert "slowest tests:\n" in txt, txt
        slow_section = txt.split("slowest tests:\n", 1)[1]
        first_slow_line = slow_section.splitlines()[0]
        assert "fast_pkg::slow_sleep" in first_slow_line, ("slow_sleep not #1", first_slow_line, txt)
        assert "package timings:\n" in txt, txt
        pkg_section = txt.split("package timings:\n", 1)[1]
        assert "fast_pkg (4 tests)" in pkg_section and "side_pkg (2 tests)" in pkg_section, pkg_section

        # 4. Native batch `--json --timings`
        p_jt = run_cmd(["test", "--json", "--timings", ws], env=env)
        assert p_jt.returncode == 0 and p_jt.stderr == "", (p_jt.returncode, p_jt.stdout, p_jt.stderr)
        dj = json.loads(p_jt.stdout)
        assert dj["ok"] is True and dj["total"] == 6 and dj["passed"] == 6 and dj["failed"] == 0, dj
        by_name = {(t["pkg"], t["name"]): t for t in dj["tests"]}
        slow_t = by_name[("fast_pkg", "slow_sleep")]
        assert slow_t["duration_us"] >= 25000, slow_t
        assert slow_t["duration_ms"] == slow_t["duration_us"] // 1000 and slow_t["duration_ms"] >= 25, slow_t
        for t in dj["tests"]:
            assert isinstance(t["duration_us"], int) and t["duration_us"] >= 0, t
            assert t["duration_ms"] == t["duration_us"] // 1000, t
        tm = dj["timings"]
        assert isinstance(tm["build_ms"], int) and tm["build_ms"] >= 0, tm
        assert isinstance(tm["run_ms"], int) and tm["run_ms"] >= 0, tm
        assert tm["tests_us"] == sum(t["duration_us"] for t in dj["tests"]), (tm, dj["tests"])
        assert [p["package"] for p in tm["packages"]] == ["fast_pkg", "side_pkg"], tm["packages"]
        assert tm["packages"][0]["tests"] == 4 and tm["packages"][1]["tests"] == 2, tm["packages"]
        assert tm["packages"][0]["tests_us"] == sum(
            t["duration_us"] for t in dj["tests"] if t["pkg"] == "fast_pkg"
        ), tm["packages"]
        assert tm["packages"][1]["tests_us"] == sum(
            t["duration_us"] for t in dj["tests"] if t["pkg"] == "side_pkg"
        ), tm["packages"]
        assert sum(p["tests_us"] for p in tm["packages"]) == tm["tests_us"], tm

        # 5. Native `--isolate --timings --json` and single bare file
        p_iso = run_cmd(["test", "--isolate", "--timings", "--json", os.path.join(ws, "fast_pkg")], env=env)
        assert p_iso.returncode == 0 and p_iso.stderr == "", (p_iso.returncode, p_iso.stdout, p_iso.stderr)
        di = json.loads(p_iso.stdout)
        assert di["ok"] is True and len(di["tests"]) == 4, di
        iso_slow = [t for t in di["tests"] if t["name"] == "slow_sleep"][0]
        assert iso_slow["duration_us"] >= 25000, iso_slow
        assert di["timings"]["tests_us"] == sum(t["duration_us"] for t in di["tests"]), di

        bare_f = os.path.join(td, "single.pion")
        with open(bare_f, "w") as f:
            f.write(
                'test "bare_slow" (w : World) {\n'
                '  io_println(w, "bare_hello")\n'
                '  sleep_ms(w, 25)\n'
                '  debug_assert(1 == 1, "ok")\n'
                '}\n'
            )
        p_bare = run_cmd(["test", "--timings", "--json", bare_f], env=env)
        assert p_bare.returncode == 0 and p_bare.stderr == "", (p_bare.returncode, p_bare.stdout, p_bare.stderr)
        db = json.loads(p_bare.stdout)
        assert db["ok"] is True and len(db["tests"]) == 1, db
        assert db["tests"][0]["duration_us"] >= 20000, db["tests"][0]
        assert "packages" not in db["timings"], db["timings"]
        assert db["timings"]["tests_us"] == db["tests"][0]["duration_us"], db

        p_bare_txt = run_cmd(["test", "--timings", bare_f], env=env)
        assert p_bare_txt.returncode == 0, (p_bare_txt.returncode, p_bare_txt.stdout, p_bare_txt.stderr)
        assert "__PION_CHILD_TIMING_" not in p_bare_txt.stdout, p_bare_txt.stdout
        assert "bare_hello" in p_bare_txt.stdout, p_bare_txt.stdout
        assert "test bare_slow ... ok (" in p_bare_txt.stdout, p_bare_txt.stdout

        # 6. Native batch with crashing/panicking test (Phase 3 replay + continuation batch)
        crash_pkg = os.path.join(td, "crash_pkg")
        os.makedirs(os.path.join(crash_pkg, "src"), exist_ok=True)
        with open(os.path.join(crash_pkg, "pion.toml"), "w") as f:
            f.write('[package]\nname = "crash_pkg"\nversion = "0.1.0"\n')
        with open(os.path.join(crash_pkg, "src", "lib.pion"), "w") as f:
            f.write(
                'test "before_crash" (w : World) {\n'
                '  io_println(w, "BEFORE_OK")\n'
                '  debug_assert(1 == 1, "ok")\n'
                '}\n'
                'test "boom_crash" (w : World) {\n'
                '  io_println(w, "ABOUT_TO_BOOM")\n'
                '  panic("intentional_timing_boom")\n'
                '}\n'
                'test "after_crash_1" (w : World) {\n'
                '  sleep_ms(w, 25)\n'
                '  debug_assert(2 == 2, "ok")\n'
                '}\n'
                'test "after_crash_2" {\n'
                '  debug_assert(3 == 3, "ok")\n'
                '}\n'
            )
        p_cr = run_cmd(["test", "--timings", "--json", crash_pkg], env=env)
        assert p_cr.returncode == 1 and p_cr.stderr == "", (p_cr.returncode, p_cr.stdout, p_cr.stderr)
        assert "__PION_BATCH_DONE_" not in p_cr.stdout and "__PION_CHILD_TIMING_" not in p_cr.stdout, p_cr.stdout
        dc = json.loads(p_cr.stdout)
        assert dc["ok"] is False and dc["passed"] == 3 and dc["failed"] == 1, dc
        cby = {t["name"]: t for t in dc["tests"]}
        assert cby["before_crash"]["ok"] is True and cby["before_crash"]["duration_us"] >= 0, cby["before_crash"]
        assert cby["boom_crash"]["ok"] is False and cby["boom_crash"]["duration_us"] >= 0, cby["boom_crash"]
        assert "intentional_timing_boom" in cby["boom_crash"].get("output", ""), cby["boom_crash"]
        assert "__PION_CHILD_TIMING_" not in cby["boom_crash"].get("output", ""), cby["boom_crash"]
        assert cby["after_crash_1"]["ok"] is True and cby["after_crash_1"]["duration_us"] >= 20000, cby["after_crash_1"]
        assert cby["after_crash_2"]["ok"] is True and cby["after_crash_2"]["duration_us"] >= 0, cby["after_crash_2"]
        assert dc["timings"]["tests_us"] == sum(t["duration_us"] for t in dc["tests"]), dc

        # 7. Wasm32 batch + --isolate with --timings --json (when node is available)
        if shutil.which("node"):
            wasm_pkg = os.path.join(td, "wasm_pkg")
            os.makedirs(os.path.join(wasm_pkg, "src"), exist_ok=True)
            with open(os.path.join(wasm_pkg, "pion.toml"), "w") as f:
                f.write('[package]\nname = "wasm_pkg"\nversion = "0.1.0"\n')
            with open(os.path.join(wasm_pkg, "src", "lib.pion"), "w") as f:
                f.write(
                    'test "w_fast" {\n'
                    '  debug_assert(1 + 2 == 3, "ok")\n'
                    '}\n'
                    'test "w_loop" {\n'
                    '  let mut acc = 0\n'
                    '  let mut i = 0\n'
                    '  while i < 50000 { acc = acc + (i & 7); i = i + 1 }\n'
                    '  debug_assert(acc > 0, "positive")\n'
                    '}\n'
                    'test "w_third" {\n'
                    '  debug_assert(9 == 9, "ok")\n'
                    '}\n'
                )
            for extra in ([], ["--isolate"]):
                p_w = run_cmd(["test", "--target", "wasm32", "--timings", "--json"] + extra + [wasm_pkg], env=env)
                assert p_w.returncode == 0 and p_w.stderr == "", (extra, p_w.returncode, p_w.stdout, p_w.stderr)
                dw = json.loads(p_w.stdout)
                assert dw["ok"] is True and dw["total"] == 3 and dw["passed"] == 3, dw
                for t in dw["tests"]:
                    assert isinstance(t["duration_us"], int) and t["duration_us"] >= 0, t
                    assert t["duration_ms"] == t["duration_us"] // 1000, t
                assert dw["timings"]["tests_us"] == sum(t["duration_us"] for t in dw["tests"]), dw
                assert dw["timings"]["packages"] == [
                    {"package": "wasm_pkg", "tests": 3, "tests_us": dw["timings"]["tests_us"]}
                ], dw["timings"]

        # 8. Capture-mode-4 boundary regressions (8150 B, 8192 B, 16384 B):
        #    zero `__PION_CHILD_TIMING_` leakage, no false `[output truncated]` on 8192 B,
        #    clean truncation + exact timing on 16384 B, and direct `bin -3 <tok> -1` refusal.
        cap_pkg = os.path.join(td, "cap_pkg")
        os.makedirs(os.path.join(cap_pkg, "src"), exist_ok=True)
        with open(os.path.join(cap_pkg, "pion.toml"), "w") as f:
            f.write('[package]\nname = "cap_pkg"\nversion = "0.1.0"\n')
        with open(os.path.join(cap_pkg, "src", "lib.pion"), "w") as f:
            f.write(
                'fn mk_str(n : Int) -> String {\n'
                '  let sb = StringBuilder()\n'
                '  let mut i = 0\n'
                '  while i < n { sb.write_string("x"); i = i + 1 }\n'
                '  sb.to_string()\n'
                '}\n'
                'test "out_8150" (w : World) {\n'
                '  io_print(w, mk_str(8150))\n'
                '  debug_assert(true, "ok")\n'
                '}\n'
                'test "out_8192" (w : World) {\n'
                '  io_print(w, mk_str(8192))\n'
                '  debug_assert(true, "ok")\n'
                '}\n'
                'test "out_16384" (w : World) {\n'
                '  io_print(w, mk_str(16384))\n'
                '  sleep_ms(w, 20)\n'
                '  debug_assert(true, "ok")\n'
                '}\n'
            )
        for extra in (["--filter", "out_8150"], ["--filter", "out_8192"], ["--filter", "out_16384"], ["--isolate"]):
            p_ct = run_cmd(["test", "--timings"] + extra + [cap_pkg], env=env)
            assert p_ct.returncode == 0, (extra, p_ct.returncode, p_ct.stdout, p_ct.stderr)
            assert "__PION_CHILD_TIMING_" not in p_ct.stdout and "__PION_BATCH_DONE_" not in p_ct.stdout, (extra, p_ct.stdout[-300:])
            if extra == ["--filter", "out_8192"]:
                assert "[output truncated]" not in p_ct.stdout, "8192 B output falsely marked truncated!"
                assert ("x" * 8192) in p_ct.stdout, len(p_ct.stdout)
            if extra == ["--filter", "out_16384"]:
                assert "[output truncated]" in p_ct.stdout, "16384 B output should be truncated"
            p_cj = run_cmd(["test", "--timings", "--json"] + extra + [cap_pkg], env=env)
            assert p_cj.returncode == 0 and p_cj.stderr == "", (extra, p_cj.returncode, p_cj.stdout, p_cj.stderr)
            dcj = json.loads(p_cj.stdout)
            for t in dcj["tests"]:
                assert isinstance(t["duration_us"], int) and t["duration_us"] >= 0, t
                if t["name"] == "out_16384":
                    assert t["duration_us"] >= 15000, t

        # Direct `bin -3 <tok> -1` must exit non-zero (refused cleanly, never silently dropping timings)
        cap_bin = os.path.join(td, "cap_bin")
        p_nr = run_cmd(["test", "--no-run", "-o", cap_bin, cap_pkg], env=env)
        assert p_nr.returncode == 0, (p_nr.returncode, p_nr.stdout, p_nr.stderr)
        p_neg1 = subprocess.run([cap_bin, "-3", "__TOK__", "-1"], capture_output=True, text=True)
        assert p_neg1.returncode != 0, (p_neg1.returncode, p_neg1.stdout, p_neg1.stderr)

        # 9. Non-contiguous duplicate package names across multiple roots aggregate into one entry
        r1 = os.path.join(td, "multi_r1")
        r2 = os.path.join(td, "multi_r2")
        for rdir, members in ((r1, ["dup_a", "mid_b"]), (r2, ["dup_a"])):
            os.makedirs(rdir, exist_ok=True)
            with open(os.path.join(rdir, "pion.toml"), "w") as f:
                m_str = ", ".join(f'"{m}"' for m in members)
                f.write(f"[workspace]\nmembers = [{m_str}]\n")
            for m in members:
                os.makedirs(os.path.join(rdir, m, "src"), exist_ok=True)
                with open(os.path.join(rdir, m, "pion.toml"), "w") as f:
                    f.write(f'[package]\nname = "{m}"\nversion = "0.1.0"\n')
                with open(os.path.join(rdir, m, "src", "lib.pion"), "w") as f:
                    f.write(f'test "{os.path.basename(rdir)}_{m}" {{ debug_assert(true, "ok") }}\n')
        p_mr = run_cmd(["test", "--timings", "--json", r1, r2], env=env)
        assert p_mr.returncode == 0 and p_mr.stderr == "", (p_mr.returncode, p_mr.stdout, p_mr.stderr)
        dmr = json.loads(p_mr.stdout)
        tpkgs = dmr["timings"]["packages"]
        assert [p["package"] for p in tpkgs] == ["dup_a", "mid_b"], tpkgs
        assert tpkgs[0]["tests"] == 2 and tpkgs[1]["tests"] == 1, tpkgs
        assert sum(p["tests_us"] for p in tpkgs) == dmr["timings"]["tests_us"], dmr["timings"]

        p_mr_txt = run_cmd(["test", "--timings", r1, r2], env=env)
        assert p_mr_txt.returncode == 0, (p_mr_txt.returncode, p_mr_txt.stdout, p_mr_txt.stderr)
        mr_pkg_sec = p_mr_txt.stdout.split("package timings:\n", 1)[1]
        assert mr_pkg_sec.count("dup_a (") == 1 and "dup_a (2 tests)" in mr_pkg_sec, mr_pkg_sec

        print("PASS: test --timings (native batch/isolate/crash/CAS/determinism/cap4/multi-root/wasm32)")
    finally:
        shutil.rmtree(td, ignore_errors=True)


if __name__ == "__main__":
    main()
