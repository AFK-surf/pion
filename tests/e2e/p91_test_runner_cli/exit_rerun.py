#!/usr/bin/env python3
"""A batch process that fails at exit after all its tests completed (SPEC.md §5.3)."""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

PIONC = str(Path(sys.argv[1]).resolve())
# The handler fails the process only when it ran more than one `note` test,
# so every test passes alone.
STUB = """#include <stdlib.h>
#include <stdio.h>
static int ran;
static void at_end(void) {
  if (ran > 1) { fputs("two notes at exit\\n", stderr); fflush(stderr); _Exit(9); }
}
long long p91_note(void) { if (!ran++) atexit(at_end); return ran; }
"""
FFI = 'extern "C" fn p91_note() -> Int\n'
NOTE = 'test "%s" { let _ = unsafe { p91_note() } }\n'
PURE = 'test "pure" { assert(1 + 1 == 2, "sum") }\n'
# Without C sources `pure` may be kept in the result cache, unless the package
# has mutable globals: the second `note` test in one process knows by the umask
# the first one left, and has libc fail the process at exit.
NO_C = """extern "C" fn libc_umask(mask : Int) -> Int = "umask"
extern "C" fn libc_atexit(f : Ptr) -> Int = "atexit"
extern "C" fn libc_exit(code : Int) -> Unit = "_exit"
pub extern "C" fn at_end() -> Unit = "q_at_end" { unsafe { libc_exit(9) } }
fn note() -> Unit {
  if (unsafe { libc_umask(255) } & 511) == 255 { let _ = unsafe { libc_atexit(c_fn_ptr(at_end)) } }
}
"""
WARN = ("warning: a shared batch of p failed at exit after all its 3 test(s) completed; each was rerun alone; "
        "batch: [a, b, pure]; batch error: two notes at exit")

with tempfile.TemporaryDirectory(prefix="pion-exit-rerun-") as t:
    root = Path(t)
    env = dict(os.environ, PION_CACHE_DIR=str(root / "cas"))
    for name in ("PION_NO_TEST_CACHE", "PION_TEST_ISOLATE", "PION_CAS_TRACE"):
        env.pop(name, None)
    (root / "p").mkdir()
    (root / "p/pion.toml").write_text('[package]\nname = "p"\nversion = "0.1.0"\n[link]\nc_sources = ["x.c"]\n')
    (root / "p/x.c").write_text(STUB)

    def tests(*names):
        (root / "p/main.pion").write_text(FFI + "".join(NOTE % n for n in names) + PURE)

    def run(*args, code=0, pkg="p"):
        p = subprocess.run([PIONC, "test", *map(str, args), str(root / pkg)], cwd=root, env=env,
                           capture_output=True, text=True)
        assert p.returncode == code, (args, p.returncode, p.stdout, p.stderr)
        return p

    def warnings(p):
        return [line for line in p.stderr.splitlines() if line.startswith("warning:")]

    def snapshot(name):
        d = json.loads((root / name).read_text())
        assert d["verified"] is True, d
        return [t["name"] for pkg in d["packages"] for t in pkg["tests"]]

    tests("a", "b")
    # Every run repeats all three tests: no pass is kept in the result cache.
    for args in ((), ("--timings",), ("--jobs", "1"), ("--jobs", "4")):
        p = run("--json", *args, "--write-reach", root / "snap.json", "--events", root / "events.ndjson")
        d = json.loads(p.stdout)
        assert d["ok"] and d["passed"] == 3 and d["isolated_reruns"] == 3, d
        assert [x["name"] for x in d["tests"]] == ["a", "b", "pure"], d
        for x in d["tests"]:
            assert x["isolated_rerun"] is True and x["batch_fail"] == "exit", d
            assert x["batch_error"] == "two notes at exit" and "batch_prior_tests" not in x and "batch_prior" not in x, d
            assert ("isolated_rerun_ms" in x) == (args == ("--timings",)), d
        assert warnings(p) == [WARN], p.stderr
        assert snapshot("snap.json") == [], d
        rows = [json.loads(line) for line in (root / "events.ndjson").read_text().splitlines()]
        units = [r for r in rows if r["event"] == "unit_done"]
        assert [(u["phase"], u["passed"], u["failed"], u["rerun"]) for u in units if u["phase"] != "isolate"] == [("run", 0, 0, 3)], units
        assert sum(u["phase"] == "isolate" and u["passed"] == 1 for u in units) == 3 and rows[-1]["isolated_reruns"] == 3, rows

    p = run()
    assert "test result: ok. 3 passed; 0 failed; 3 isolated reruns" in p.stdout.splitlines(), p.stdout
    assert warnings(p) == [WARN], p.stderr

    # The snapshot vouches for none of them, so a later run selects all three.
    d = json.loads(run("--json", "--affected-from", root / "snap.json").stdout)
    assert [x["name"] for x in d["tests"]] == ["a", "b", "pure"], d

    # A process that exits cleanly leaves no mark, and its passes count.
    tests("a")
    p = run("--json", "--write-reach", root / "snap.json")
    d = json.loads(p.stdout)
    assert d["passed"] == 2 and "isolated_reruns" not in d and not warnings(p), (d, p.stderr)
    assert snapshot("snap.json") == ["a", "pure"], d
    d = json.loads(run("--json", "--affected-from", root / "snap.json").stdout)
    assert d["tests"] == [], d

    # Tests that also fail alone are reported as failed; the batch keeps its one warning.
    tests("a", "b")
    (root / "p/x.c").write_text(STUB.replace("ran > 1", "ran > 0"))
    p = run("--json", code=1)
    d = json.loads(p.stdout)
    assert [(x["name"], x["ok"], x.get("batch_fail")) for x in d["tests"]] == [
        ("a", False, None), ("b", False, None), ("pure", True, "exit")], d
    assert d["isolated_reruns"] == 1 and warnings(p) == [WARN], (d, p.stderr)

    def plain_package(name, code):
        (root / name).mkdir(exist_ok=True)
        (root / name / "pion.toml").write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\n')
        (root / name / "main.pion").write_text(code)

    # A pass out of a batch that failed at exit is not kept in the result cache;
    # one out of a batch that exited cleanly is, for the same test.
    def no_c(*names):
        plain_package("q", NO_C + "".join('test "%s" { note() }\n' % n for n in names) + PURE)
    no_c("a", "b")
    for _ in range(2):
        d = json.loads(run("--json", pkg="q").stdout)
        assert [(x["name"], x.get("batch_fail")) for x in d["tests"]] == [("a", "exit"), ("b", "exit"), ("pure", "exit")], d
        assert d["tests"][0]["batch_error"] == "exit status 9", d
    no_c("a")
    d = json.loads(run("--json", pkg="q").stdout)
    assert d["passed"] == 2 and "isolated_reruns" not in d, d
    no_c("a", "b")
    d = json.loads(run("--json", pkg="q").stdout)
    assert [(x["name"], x.get("batch_fail")) for x in d["tests"]] == [("a", "exit"), ("b", "exit"), ("pure", None)], d

    # Exit status 127 of a test is not "the process did not start".
    seen = root / "seen"
    plain_package("s", f"""extern "C" fn libc_exit(code : Int) -> Unit = "_exit"
test "first" (w : World) {{
  if !fs_exists(w, {json.dumps(str(seen))}) {{
    let _ = fs_write(w, {json.dumps(str(seen))}, "")
    unsafe {{ libc_exit(127) }}
  }}
}}
""" + PURE)
    for args in ((), ("--timings",)):
        seen.unlink(missing_ok=True)
        p = run("--json", "--no-test-cache", *args, "--write-reach", root / "snap127.json", pkg="s")
        d = json.loads(p.stdout)
        first, pure = d["tests"]
        assert d["passed"] == 2 and d["isolated_reruns"] == 1 and first["batch_error"] == "exit status 127", d
        assert first["batch_fail"] == "failed" and "isolated_rerun" not in pure, d
        assert len(warnings(p)) == 1 and "test s::first failed in shared batch (first test)" in p.stderr, p.stderr
        assert snapshot("snap127.json") == ["pure"], d

print("exit rerun tests passed")
