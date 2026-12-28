#!/usr/bin/env python3
"""A dependency whose lines moved while its interface did not: warm errors point to
the new lines (CLI and `check --server`), and importers keep their check and their
objects. usage: stale.py <pionc> <work>"""
import json, os, pathlib, subprocess, sys

PIONC, WORK = os.path.abspath(sys.argv[1]), pathlib.Path(sys.argv[2]).resolve()
DEP = """pub fn api(n : Int) -> Int {
  helper(n)
}
%s
fn helper(n : Int) -> Int {
  n + 1
}

pub fn shaped(n : Int, k~ : Int = helper(1)) -> Int {
  n + k
}

pub fn mapped(n : Int, ok~ : Bool = fs_mmap_ro("/x").is_ok()) -> Int {
  if ok { n } else { 0 }
}
"""
OK = 'import "dep"\n\nfn main() -> Int {\n  dep::api(41) - dep::shaped(40)\n}\n'
PRIVATE = OK + "\nfn zz() -> Int {\n  dep::helper(1)\n}\n"
DEFAULT = OK + "\n#no_io\nfn zz(a : Int) -> Int {\n  dep::mapped(a)\n}\n"

for name, extra in (("dep", ""), ("app", '\n[dependencies]\ndep = { path = "../dep" }\n')):
    (WORK / name / "src").mkdir(parents=True)
    (WORK / name / "pion.toml").write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\n{extra}')
app, dep = WORK / "app/src/main.pion", WORK / "dep/src/dep.pion"


def run(args, cache="warm", trace=False):
    env = dict(os.environ, PION_CACHE_DIR=str(WORK / cache))
    if trace:
        env["PION_CAS_TRACE"] = "1"
    return subprocess.run([PIONC, *args], env=env, capture_output=True, text=True)


def check(text, cache="warm"):
    app.write_text(text)
    return run(["check", "--json", str(WORK / "app")], cache).stdout.strip()


def build(release):
    app.write_text(OK)
    p = run(["build", *(["--release"] if release else []), "-o", str(WORK / "bin"), str(WORK / "app")], trace=True)
    assert p.returncode == 0, p.stderr
    return p.stderr


def at(line):
    """What each error must say when `fn helper` starts on `line`."""
    out = json.loads(check(PRIVATE))
    edits = out["diagnostics"][0]["edits"]
    assert [(e["file"].endswith("dep/src/dep.pion"), e["line"], e["col"], e["replacement"]) for e in edits] == [(True, line, 1, "pub ")], out
    d = json.loads(check(DEFAULT))["diagnostics"][0]
    assert d["code"] == "E_NO_IO_VIOLATION" and d["file"].endswith("dep/src/dep.pion"), d
    assert (d["line"], d["col"]) == (line + 8, 47), d


def moved(trace):
    """`dep` is new in the cache and `app` is not."""
    assert " pkg=dep MISS " in trace and " pkg=app HIT " in trace and " pkg=app MISS " not in trace, trace


server = None


def ask(req):
    server.stdin.write(json.dumps(req) + "\n")
    server.stdin.flush()
    return server.stdout.readline().strip()


dep.write_text(DEP % "")
assert check(OK) == '{"ok":true,"diagnostics":[]}'
for release in (False, True):
    build(release)
at(5)
app.write_text(OK)
server = subprocess.Popen([PIONC, "check", "--server", str(WORK / "app")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=dict(os.environ, PION_CACHE_DIR=str(WORK / "warm")))
req = [dict(id=i, files={"src/main.pion": t}) for i, t in enumerate((PRIVATE, DEFAULT))]
first = [ask(r) for r in req]

for i, pad in enumerate(("\n", "\n\n// Three lines down.\n")):
    dep.write_text(DEP % pad)
    app.write_text(OK)
    p = run(["check", "--json", str(WORK / "app")], trace=True)
    assert p.stdout.strip() == '{"ok":true,"diagnostics":[]}'
    moved(p.stderr)
    at(5 + pad.count("\n"))
    ask(dict(id=9, reload=True))
    got = [ask(r) for r in req]
    assert got[0] != first[0] and got[1] != first[1], got
    first = got
    for t, line in zip((PRIVATE, DEFAULT), got):
        cold = json.loads(check(t, f"cold{i}"))
        assert json.loads(check(t)) == cold and json.loads(line)["diagnostics"] == cold["diagnostics"], (line, cold)
    for release in (False, True):
        moved(build(release))
server.stdin.close()
assert server.wait() == 0

# Only `pionc test` loads dev dependencies; a production file importing one is an
# error there. Cold and warm print the same.
(WORK / "app/pion.toml").write_text('[package]\nname = "app"\nversion = "0.1.0"\n\n[dev-dependencies]\ndep = { path = "../dep" }\n')
app.write_text(PRIVATE)
(WORK / "app/src/main_test.pion").write_text('import "dep"\n\ntest "one" {\n  assert_eq(dep::api(1), 2)\n}\n')
out = [run(["test", "--json", str(WORK / "app")], c).stdout for c in ("dev", "dev", "warm")]
assert '"code":"E_DEV_DEPENDENCY_IMPORT"' in out[0] and '"replacement":"pub "' in out[0] and len(set(out)) == 1, out
print("[PASS] moved dependency lines")
