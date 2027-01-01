"""pionc test --report. Run directly with a pionc path or from p91."""
import json
import os
from pathlib import Path
import re
import shutil
import signal
import select
import subprocess
import sys
import tempfile


def seed_ccver(cas_dir):
    seed = os.environ.get("PION_E2E_CCVER_SEED", "")
    if os.environ.get("TOOLCHAINS") or not seed or not os.path.isdir(seed):
        return
    dst = Path(cas_dir) / "ccver"
    if dst.exists():
        return
    files = [Path(seed) / n for n in os.listdir(seed)]
    files = [p for p in files if p.is_file() and not p.is_symlink()]
    if not files:
        return
    try:
        dst.mkdir(parents=True, exist_ok=True)
        for p in files:
            shutil.copy2(p, dst / p.name)
    except OSError:
        pass

compiler = str(Path(sys.argv[1]).resolve())
MARK = b'{"pion_test_report":1,'
OK = "assert(1 + 1 == 2, \"sum\")"


def package(name, code, manifest=""):
    path = root / name
    path.mkdir(parents=True)
    (path / "pion.toml").write_text(f'[package]\nname = "{path.name}"\nversion = "0.1.0"\n{manifest}')
    (path / "main.pion").write_text(code)
    return path


def workspace(name, **members):
    path = root / name
    path.mkdir()
    (path / "pion.toml").write_text(f"[workspace]\nmembers = {json.dumps(list(members))}\n")
    for member, code in members.items():
        package(f"{name}/{member}", code)
    return path


def test(*args, rc=0, **overrides):
    p = subprocess.run([compiler, "test", *map(str, args)], cwd=root, env={**env, **overrides}, capture_output=True, timeout=60)
    assert p.returncode == rc, (args, p.returncode, p.stdout, p.stderr)
    return p


def marked(doc):
    return MARK + doc[1:]


def same(*args, rc=0):
    """The report is what --json prints plus the mark, and the text run is what it is without it."""
    report.unlink(missing_ok=True)
    want = test("--json", *args, rc=rc)
    text = test(*args, rc=rc)
    for flags, out in ((["--report", report], text), ([f"--report={report}", "--json"], want)):
        p = test(*flags, *args, rc=rc)
        assert p.stdout == out.stdout and p.stderr == out.stderr, (args, p, out)
        assert report.read_bytes() == marked(want.stdout), (args, report.read_bytes(), want.stdout)
    return json.loads(want.stdout)


def tool_fails(says, *args, **overrides):
    """What a C compiler, QBE or the linker says is in the report as under --json, and once on the terminal."""
    def plain(b):  # names of temporary files and cached vs staged cstub objects
        b = re.sub(
            rb"cstub_stage\.tmp\.[^/\\]+[/\\]+obj_[0-9]+\.o|cstub_[0-9a-fA-F]+\.o",
            b"cstub.o",
            b,
        )
        return re.sub(rb"[0-9a-fA-F]{6,}|[0-9]+", b"N", b)
    want, text = test("--json", *args, rc=1, **overrides), test(*args, rc=1, **overrides)
    report.unlink(missing_ok=True)
    p = test("--report", report, *args, rc=1, **overrides)
    assert says in json.loads(want.stdout)["error"] and says in json.loads(report.read_text())["error"], (want, report.read_text())
    assert plain(report.read_bytes()) == plain(marked(want.stdout)), (report.read_bytes(), want.stdout)
    assert p.stdout == text.stdout and plain(p.stderr) == plain(text.stderr), (p.stderr, text.stderr)
    assert not re.search(rb"[\x01\x02]", p.stderr + report.read_bytes()), (p.stderr, report.read_bytes())


def killed(sig):
    """A run ended by `sig` while a test runs leaves no report, not the earlier one."""
    ready, release = root / f"ready{sig}", root / f"release{sig}"
    os.mkfifo(ready)
    os.mkfifo(release)
    path = package(f"blocked{sig}", f'''test "blocked" (w : World) {{
  let _ = fs_append(w, {json.dumps(str(ready))}, "r")
  let _ = fs_append(w, {json.dumps(str(release))}, "x")
}}
''')
    test("--report", report, good)
    assert json.loads(report.read_text())["ok"] is True
    fd = os.open(ready, os.O_RDWR | os.O_NONBLOCK)
    p = subprocess.Popen([compiler, "test", "--report", report, path], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))  # `sh ... &` ignores it
    try:
        assert select.select([fd], [], [], 30)[0], p.poll()
        assert not report.exists() and p.poll() is None
        p.send_signal(sig)
        assert p.wait(timeout=10) != 0
        assert not report.exists() and not [f for f in root.iterdir() if ".tmp" in f.name], list(root.iterdir())
    finally:
        if p.poll() is None:
            p.kill()
        # Lets a test process that outlived the runner end.
        reader = os.open(release, os.O_RDWR | os.O_NONBLOCK)
        p.communicate(timeout=10)
        os.close(reader)
        os.close(fd)


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp).resolve()
    # Cached passes would leave nothing to build or run the second time.
    seed_ccver(root / "cas")
    env = {**os.environ, "PION_CACHE_DIR": str(root / "cas"), "PION_NO_TEST_CACHE": "1"}
    report = root / "report.json"
    good = package("good", f'test "one" {{ {OK} }}\ntest "two" {{ {OK} }}\n')
    bad = package("bad", f'test "one" {{ {OK} }}\ntest "no" {{ panic("broken") }}\n')
    pair = workspace("pair", a=f'test "a" {{ {OK} }}\n', b='test "b" { panic("broken") }\n')
    half = workspace("half", a='fn f() -> Int { "text" }\ntest "a" { let _ = f() }\n', b=f'test "b" {{ {OK} }}\n')
    lost = package("lost", f'test "one" {{ {OK} }}\n', '[dependencies]\nnone = { path = "../none" }\n')
    bare = root / "bare.pion"
    bare.write_text(f'test "bare" {{ {OK} }}\n')
    bare_bad = root / "bare_bad.pion"
    bare_bad.write_text('test "bare" { panic("broken") }\n')

    assert same(good)["passed"] == 2
    assert same(bad, rc=1)["failed"] == 1
    assert same("--isolate", bad, rc=1)["failed"] == 1
    assert same(pair, rc=1)["total"] == 2
    assert same("--filter", "one", good, bad)["filtered_out"] == 2
    assert same("--no-run", good)["no_run"] is True
    assert same(bare)["passed"] == 1
    assert same(bare_bad, rc=1)["failed"] == 1
    assert same("--no-run", bare)["no_run"] is True
    snap = root / "snap.json"
    assert same("--write-reach", snap, good)["reach_snapshot"] == {"written": True}
    assert same("--write-reach", snap, bad, rc=1)["reach_snapshot"]["written"] is False
    # No tests ran, or not all: the error, whatever else the text run does.
    for args in ((half,), (lost,), (lost, good), ("--write-reach", snap, lost), ("--filter", "none", good), (root / "absent.pion",)):
        d = same(*args, rc=1)
        assert d["ok"] is False and "tests" not in d, (args, d)
    print("--report equals --json: passes, failures, workspace, bare files, --no-run, errors OK")

    # What a failing C compiler or linker says, for one source (compiled in place) and several.
    def with_c(name, **sources):
        files = json.dumps([f"{s}.c" for s in sources])
        path = package(name, 'extern "C" fn a() -> Int\ntest "c" { assert(unsafe { a() } == 1, "c") }\n', f"[link]\nc_sources = {files}\n")
        for s, code in sources.items():
            (path / f"{s}.c").write_text(code + "\n")
        return path
    a, b = "long long a(void) { return 1; }", "long long b(void) { return 2; }"
    assert same(with_c("c_good", a=a, b=b))["passed"] == 1
    tool_fails("missing_cx", with_c("c_link", a="long long missing_cx(void); long long a(void) { return missing_cx(); }"))
    tool_fails("c_one_says", with_c("c_one", a=a + "\n#error c_one_says"))
    tool_fails("c_two_says", with_c("c_two", a=a, b=b + "\n#error c_two_says"))
    tool_fails("c_two_says", "--jobs", "1", root / "c_two")
    qbe = root / "bad_qbe"
    qbe.write_text("#!/bin/sh\necho qbe_says >&2\nexit 1\n")
    qbe.chmod(0o755)
    tool_fails("qbe_says", package("qbe", f'test "one" {{ {OK} }}\n'), PION_QBE=str(qbe))
    # Past what an error message keeps, the terminal still has all of it.
    many_errors = "\n".join(f"#warning filler number {i} of a long output" for i in range(300))
    p = test("--report", report, with_c("c_long", a=a + "\n" + many_errors + "\n#error c_long_end"), rc=1)
    assert b"filler number 299 " in p.stderr and b"c_long_end" in p.stderr, p.stderr[-2000:]
    assert "output truncated" in json.loads(report.read_text())["error"], report.read_text()
    print("--report has what a failing C compiler, QBE or linker says OK")

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
        killed(sig)
    print("--report of a run that was killed: none left OK")

    # Both files next to each other.
    events = root / "events.ndjson"
    test("--report", report, "--events", events, good)
    assert json.loads(report.read_text())["passed"] == json.loads(events.read_text().splitlines()[-1])["passed"] == 2

    # Refused before any test runs, whatever is there stays.
    marker = root / "ran"
    marks = package("marks", 'test "mark" (w : World) { let _ = fs_write(w, "%s", "") }\n' % marker)
    test("--write-reach", snap, good)
    old_events = events.read_bytes()
    for path, args in (
        (marks / "main.pion", []), (marks / "pion.toml", []), (events, ["--events", events]),
        (snap, ["--affected-from", snap]), (snap, ["--write-reach", snap]), (marks, []),
    ):
        old = path.read_bytes() if path.is_file() else None
        p = test("--report", path, *args, marks, rc=1)
        assert b"--report" in p.stderr and not marker.exists(), (path, p)
        assert old is None or path.read_bytes() == old, path
    assert events.read_bytes() == old_events
    test("--report", root / "cas" / "report.json", marks, rc=1)
    assert not marker.exists() and not (root / "cas" / "report.json").exists()
    test("--report", bare, bare, rc=1)
    assert bare.read_text().startswith("test")
    for flags in (["--report"], ["--report", "-"], ["--report="], ["--report", "--json"]):
        p = test(*flags, rc=1)
        assert b"--report requires" in p.stdout + p.stderr, (flags, p)

    # Not there yet, but the next run would read it. Without a lockfile, too.
    for path in (marks / "pion.lock", marks / "extra.pion", marks / "Extra.PION", marks / "sub" / "pion.toml"):
        p = test("--report", path, marks, rc=1)
        assert b"has the name of a source file, manifest or lockfile" in p.stderr and not path.exists() and not marker.exists(), (path, p)
    test(marks)
    marker.unlink()

    # An existing file is replaced only when it is a report: an input that no
    # build has found yet, here because of the type error, looks like any other.
    fixture = 'fn f() -> Int { "text" }\nlet data : String = include_str("fix.json")\ntest "f" { assert(data.length() > 0, "f") }\n'
    fix = package("fix", fixture) / "fix.json"
    for text, args in (('{"ok":true}\n', fix.parent), ("notes\n", lost), ("", marks), ('{"ok":true,"pion_test_report":1}\n', marks)):
        fix.write_text(text)
        p = test("--report", fix, args, rc=1)
        assert b"is not a report of `pionc test`" in p.stderr and fix.read_text() == text and not marker.exists(), p
    d = json.loads(test("--json", "--write-reach", snap, "--report", fix, marks, rc=1).stdout)
    assert "is not a report" in d["error"] and d["reach_snapshot"]["written"] is False, d
    report.unlink(missing_ok=True)
    test("--report", report, good)
    test("--report", report, lost, rc=1)
    assert json.loads(report.read_text())["ok"] is False
    if os.name == "posix" and os.geteuid() != 0:
        # An earlier report that cannot be removed ends the run before any test.
        fixed = root / "fixed"
        fixed.mkdir()
        test("--report", fixed / "r.json", good)
        old = (fixed / "r.json").read_bytes()
        fixed.chmod(0o555)
        p = test("--report", fixed / "r.json", marks, rc=1)
        fixed.chmod(0o755)
        assert b"--report cannot remove the earlier report" in p.stderr and not marker.exists(), p
        assert (fixed / "r.json").read_bytes() == old
    print("--report path rules OK")

    # The path becomes a directory while the tests run: the results stay, only success turns into 5.
    def blocked(name, last):
        return package(name, f'''test "block" (w : World) {{
  let _ = fs_remove(w, {json.dumps(str(report))})
  let _ = fs_mkdir_p(w, {json.dumps(str(report))})
}}
test "last" {{ {last} }}
''')
    for path, rc, line in ((blocked("late", OK), 5, b"test result: ok. 2 passed"), (blocked("late_bad", 'panic("broken")'), 1, b"1 failed")):
        report.unlink(missing_ok=True)
        p = test("--report", report, path, rc=rc)
        assert line in p.stdout and p.stderr.count(b"test report not written") == 1, p
        assert not list(report.iterdir()) and not [f for f in root.iterdir() if ".tmp" in f.name], list(root.iterdir())
        report.rmdir()

    # Someone else's file appears at the path meanwhile: it stays.
    taken = package("taken", f'''test "take" (w : World) {{ let _ = fs_write(w, {json.dumps(str(report))}, "mine") }}
test "last" {{ {OK} }}
''')
    for flags in ([], ["--json"]):
        report.unlink(missing_ok=True)
        p = test("--report", report, *flags, taken, rc=5)
        assert b"something else was created at" in p.stderr and report.read_text() == "mine", p
    report.unlink()

    # Tests still start while other packages are being built; --events is what ends that.
    many = workspace("many", **{f"m{i}": f'test "t{i}" {{ {OK} }}\n' for i in range(4)})
    def overlapped(*flags):
        cas = root / f"cas_{len(flags)}{flags[0]}"
        seed_ccver(cas)
        p = test(*flags, "--jobs", "4", many, PION_CAS_TRACE="1", PION_CACHE_DIR=str(cas))
        return [int(n) for n in re.findall(rb"overlapped=(\d+)", p.stderr)]
    assert overlapped("--no-test-cache") == overlapped("--report", report) == [4], (overlapped("--no-test-cache"), overlapped("--report", report))
    assert overlapped("--events", events, "--no-test-cache") != [4]
    print("--report unwritten, build/run overlap OK")
