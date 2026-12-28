"""pionc test --events. Run directly with a pionc path or from p91."""
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import tempfile


def run(*args, rc=0, overrides=None):
    p = subprocess.run([compiler, "test", "--json", *args], env={**env, **(overrides or {})},
                       capture_output=True, timeout=30)
    assert p.returncode == rc, (args, p.returncode, p.stdout, p.stderr)
    assert json.loads(p.stdout)["ok"] == (rc == 0), p.stdout
    return p.stdout


def package(name, code):
    path = root / name
    path.mkdir()
    (path / "pion.toml").write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\n')
    (path / "main.pion").write_text(code)
    return path


def read_events():
    raw = events.read_bytes()
    assert raw.endswith(b"\n"), raw
    rows = [json.loads(line) for line in raw[:-1].split(b"\n")]
    assert all(type(r["ts_ms"]) is int for r in rows), rows
    assert rows[0]["event"] == "run_start", rows
    return rows


def check(total, failed=0, target="native", isolate=False):
    rows = read_events()
    first, last = rows[0], rows[-1]
    assert first["jobs"] > 0, first
    if not total:
        assert first["packages"] == [], first
    assert first["target"] == target and first["isolate"] is isolate, first
    assert first["total"] == total == last["total"], rows
    assert first["build_ms"] == last["build_ms"] >= 0 and last["run_ms"] >= 0, rows
    assert last["event"] == "summary" and last["ok"] == (failed == 0), last
    assert last["failed"] == failed and last["passed"] == total - failed, last
    starts, done = {}, {}
    for row in rows[1:-1]:
        u = row["unit"]
        assert row["pkg"] in first["packages"], row
        assert len(row["indices"]) == len(row["tests"]) > 0, row
        if row["event"] == "unit_start":
            assert u not in starts, row
            starts[u] = row
        else:
            assert row["event"] == "unit_done" and u not in done, row
            assert row["duration_ms"] >= 0, row
            for key in ("pkg", "indices", "tests", "phase"):
                assert starts[u][key] == row[key], row
            assert row["ok"] == (row["passed"] == len(row["tests"])), row
            done[u] = row
    assert starts.keys() == done.keys(), rows
    assert sum(d["passed"] for d in done.values()) == total - failed, rows
    assert sum(d["failed"] for d in done.values()) == failed, rows
    assert sum(d["rerun"] for d in done.values()) == last["isolated_reruns"], rows
    assert sum(d["phase"] == "isolate" for d in done.values()) == last["isolated_reruns"], rows
    return list(done.values())


def before_run_failure(expected, *args, overrides=None):
    # A failed invocation must neither replace a previous report nor
    # leave an empty or half-started stream at a new destination.
    previous = b'{"event":"summary","total":42}\n'
    events.write_bytes(previous)
    for exists in (True, False):
        err = run("--events", events, *args, rc=1, overrides=overrides)
        assert expected in json.loads(err)["error"], (args, err)
        if exists:
            assert events.read_bytes() == previous, args
            events.unlink()
        else:
            assert not events.exists(), args


def interrupt():
    # Two workers and two blocked tests. Once both have signalled, the worker
    # that ran fast must have emitted unit_done and started the third test.
    ready, release = root / "ready", root / "release"
    os.mkfifo(ready)
    os.mkfifo(release)
    code = 'test "fast" { debug_assert(true) }\n'
    for name in ("blocked_a", "blocked_b"):
        code += f'''test "{name}" (w : World) {{
  let _ = fs_append(w, {json.dumps(str(ready))}, "r")
  let _ = fs_append(w, {json.dumps(str(release))}, "x")
}}
'''
    pkg = package("interrupt", code)
    fd = os.open(ready, os.O_RDWR | os.O_NONBLOCK)
    p = subprocess.Popen([compiler, "test", "--isolate", "--jobs", "2", "--json",
                          "--events", events, pkg], env=env, stdout=subprocess.PIPE)
    signalled = 0
    try:
        for _ in range(2):
            assert select.select([fd], [], [], 20)[0], p.poll()
            assert os.read(fd, 1) == b"r"
            signalled += 1
        rows = read_events()
        assert p.poll() is None and p.pid > 0
        assert len(rows) == 5 and rows[0]["total"] == 3, rows
        done = [r for r in rows if r["event"] == "unit_done"]
        assert len(done) == 1 and done[0]["tests"] == ["fast"] and done[0]["passed"] == 1, rows
        pending = {r["tests"][0] for r in rows if r["event"] == "unit_start"
                   and r["unit"] != done[0]["unit"]}
        assert pending == {"blocked_a", "blocked_b"}, rows
        p.kill()
        assert p.wait(timeout=5) < 0
        assert read_events() == rows
        print("Interrupted driver, durable prefix:", json.dumps(rows))
    finally:
        if p.poll() is None and p.pid > 0:
            p.kill()
        # Opening the read side releases both exact children. No group signals.
        reader = os.open(release, os.O_RDWR | os.O_NONBLOCK)
        try:
            for _ in range(signalled):
                assert select.select([reader], [], [], 10)[0]
                assert os.read(reader, 1) == b"x"
            p.communicate(timeout=10)
        finally:
            os.close(reader)
            os.close(fd)


compiler = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    events = root / "events.ndjson"
    cache = root / "cache"
    env = dict(os.environ, PION_CACHE_DIR=str(cache), PION_TEST_ISOLATE="0")
    tests = ''.join(f'test "item{i}" {{ debug_assert(true) }}\n' for i in range(33))
    a, b = package("first", tests), package("second", tests)
    args = ["--jobs", "4", a, b]
    events.write_text("stale\n")
    streamed = run("--events", events, *args)
    assert streamed == run(*args) == run(f"--events={events}", *args)
    units = check(66)
    assert read_events()[0]["jobs"] == 4
    assert read_events()[0]["packages"] == ["first", "second"]
    assert sorted((u["pkg"], i, name) for u in units for i, name in zip(u["indices"], u["tests"])) == [
        (pkg, i, f"item{i}") for pkg in ("first", "second") for i in range(33)]
    run("--filter=item32", "--events", events, a)
    assert check(1)[0]["indices"] == [32]
    run("--filter=absent", "--allow-empty", "--events", events, a)
    assert check(0) == []
    snap = root / "snapshot.json"
    run("--write-reach", snap, "--events", events, a)
    run("--affected-from", snap, "--events", events, a)
    assert check(0) == []
    crash = package("crash", '''test "before" { debug_assert(true) }
test "crash" { panic("boom") }
test "after" { debug_assert(true) }
test "end" { debug_assert(true) }
''')
    for jobs in ("1", "4"):
        run("--no-test-cache", "--events", events, "--jobs", jobs, crash, rc=1)
        units = check(4, 1)
        assert [(u["phase"], u["indices"], u["passed"], u["failed"], u["rerun"]) for u in units] == [
            ("run", [0, 1, 2, 3], 1, 0, 1), ("continue", [2, 3], 2, 0, 0),
            ("isolate", [1], 0, 1, 0)], units
    # Two simultaneous failures exercise the parallel continuation and
    # replay queues. A continuation failing immediately isolates its tail.
    more = package("more", (crash / "main.pion").read_text().replace(
        'test "after" { debug_assert(true) }', 'test "after" { panic("again") }'))
    run("--no-test-cache", "--events", events, "--jobs", "4", more, crash, rc=1)
    units = check(8, 3)
    assert sorted(u["rerun"] for u in units if u["phase"] == "continue") == [0, 2], units
    print("Parallel cold/warm, stdout parity, selection, crash/continue/isolate OK")
    interrupt()
    bare = root / "bare.pion"
    bare.write_text('test "one" { debug_assert(true) }\ntest "two" { debug_assert(true) }\n')
    run("--events", events, bare)
    check(2)
    assert read_events()[0]["packages"] == [""]
    run("--filter=item32", "--events", events, crash, a)
    assert read_events()[0]["packages"] == ["first"]
    before_run_failure("matched --filter", "--filter=absent", bare)
    before_run_failure("matched --filter", "--filter=absent", a, b)
    missing = 'extern "C" fn p91_missing_event_symbol() -> Int\n'
    broken = missing + 'test "broken" { debug_assert(unsafe { p91_missing_event_symbol() } == 42) }\n'
    bad_file = root / "broken.pion"
    bad_file.write_text(broken)
    before_run_failure("linker failed", bad_file)
    bad_pkg = package("broken_pkg", broken)
    before_run_failure("linker failed", a, bad_pkg)
    app = package("bad_app", missing + 'pub fn main(w : World) -> Int { unsafe { p91_missing_event_symbol() } }\n'
                  'test "ok" { debug_assert(true) }\n')
    with (app / "pion.toml").open("a") as f:
        f.write("\n[test]\nbuild_bin = true\n")
    before_run_failure("[test] build_bin", app)
    no_node = root / "no_node"
    no_node.mkdir()
    before_run_failure("node not found", "--target", "wasm32", bare, overrides={"PATH": str(no_node)})
    before_run_failure("missing runtime", "--target", "wasm32", a,
                       overrides={"PION_WASM_RT": str(no_node)})
    run("--events", events, "--target", "wasm32", "--allow-empty", "--filter=absent", bare,
        overrides={"PATH": str(no_node)})
    assert check(0, target="wasm32") == []
    print("Pre-run failure preserves old and absent destinations: filters, link, build_bin, Node, runtime OK")
    text = [compiler, "test", "--jobs", "1", bare]
    assert subprocess.check_output(text, env=env) == subprocess.check_output(
        text + ["--events", events], env=env)
    check(2)
    if shutil.which("node"):
        run("--events", events, "--target", "wasm32", a, b)
        check(66, target="wasm32")
        run("--events", events, "--target", "wasm32", "--isolate", bare)
        assert len(check(2, target="wasm32", isolate=True)) == 2
        run("--events", events, "--target", "wasm32", crash, rc=1)
        check(4, 1, target="wasm32")
        print("Wasm32 multi-package, isolated and failing receipts OK")

    for opts in [[], [""], ["-"], [a], [a / "pion.lock"], [cache / "bad"],
                 [root / "missing" / "out"], [events, "--no-run"],
                 [snap, "--affected-from", snap], [events, "--write-reach", root / "." / events.name]]:
        err = run(a, "--events", *opts, rc=1)
        assert b"--events" in err, err
    run("--events=", a, rc=1)
    emb = package("embed", 'let MSG : String = include_str("data.txt")\ntest "ok" { debug_assert(MSG == "ok") }\n')
    data = emb / "data.txt"
    data.write_text("ok")
    native = package("native_code", 'extern "C" fn read_answer() -> Int = "val"\ntest "ok" { debug_assert(unsafe { read_answer() } == 42) }\n')
    with (native / "pion.toml").open("a") as f:
        f.write('\n[link]\nc_sources = ["shim.c"]\n')
    (native / "shim.c").write_text('#include "outer.h"\nint val(void) { return ANSWER; }\n')
    (native / "outer.h").write_text('#include "inner.h"\n')
    header = native / "inner.h"
    header.write_text("#define ANSWER 42\n")
    alias = root / "alias"
    alias.symlink_to(bare)
    for path, target in [(bare, bare), (alias, bare), (a / "main.pion", a),
                         (a / "pion.toml", a), (data, emb), (data, emb / "main.pion"),
                         (header, native)]:
        before = path.read_bytes()
        for _ in range(2):
            error = run("--events", path, target, rc=1)
            assert b"--events" in error, (path, target, error)
            assert before == path.read_bytes()
    assert b"--events" in run("--target", "wasm32", "--events", data, emb, rc=1)
    assert data.read_text() == "ok"
    remove_log = root / "remove.pion"
    remove_log.write_text('test "unlink" (w : World) { let _ = fs_remove(w, ' +
                          json.dumps(str(events)) + ') }\n')
    assert b"--events" in run("--events", events, remove_log, rc=1)
    assert not events.exists()
    print("PASS: --events argument errors, protected inputs and CAS")
