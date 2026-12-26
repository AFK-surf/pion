#!/bin/sh
# Cold and incremental weak specialization ownership across a re-export.
set -eu
python3 -SI - "${1:?pionc}" <<'PY'
import os, re, subprocess, sys, tempfile
from pathlib import Path

compiler = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    env = dict(os.environ, PION_CAS_TRACE="1", PION_TRACE_CAS="1")
    for name in ("PION_NO_TEST_CACHE", "PION_VERIFY_MONO_CANON", "PION_KEEP_NATIVE_SSA",
                 "PION_NO_FORK_EMIT", "PION_WS_PAR_MIN_PKG_BYTES", "PION_WS_PAR_MAX_ANC_BYTES"):
        env.pop(name, None)

    def package(name, deps, src):
        p = d / name
        p.mkdir(exist_ok=True)
        manifest = f'[package]\nname = "{name}"\nversion = "0.1.0"\n[dependencies]\n'
        for dep in deps:
            manifest += f'{dep} = {{ path = "../{dep}" }}\n'
        (p / "pion.toml").write_text(manifest)
        (p / "main.pion").write_text(src)

    # Below four non-generic functions the empty stub keys dependents on full source.
    def producer(expr):
        package("pa", [], '''
pub fn pick[T](x : T, n : Int) -> T {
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
fn private_value() -> Int { ''' + expr + ' }\n')

    def run(*args, **opts):
        result = subprocess.run([compiler, *args], env={**env, **opts},
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        print(result.stdout, end="")
        assert result.returncode == 0 and "reach_mismatch" not in result.stdout
        return result.stdout

    def build(cache, jobs, target="pc", **opts):
        env["PION_CACHE_DIR"] = str(d / cache)
        log = run("build", "--release", "--jobs", str(jobs), "-o", d / "bin", d / target, **opts)
        subprocess.run([d / "bin"], check=True)
        return {p: (s, k) for p, s, k in re.findall(r'pkg=(\w+) (HIT|MISS) key=(\w+)', log)}

    def symbols(rows, pkg):
        path, = (d / "cold/sig").glob(rows[pkg][1] + "*.monos")
        lines = path.read_text().splitlines()
        assert lines[0] == "monos v1"
        return set(lines[1:])

    package("pb", ["pa"], 'import "pa"\npub use pa::pick\npub use pa::value\n//' + "x"*512 + "\n")
    for triangle in (False, True):
        producer("pick(1, 2)")
        print("triangle" if triangle else "chain")
        deps = ["pa", "pb"] if triangle else ["pb"]
        imports = ''.join(f'import "{dep}"\n' for dep in deps)
        owner = "pa" if triangle else "pb"
        package("pc", deps, imports +
                'pub fn calc() -> Int { ' + owner + '::pick(41, 3) + pb::value() }\n'
                'pub fn main() -> Int { calc() - 42 }\n')
        cold = build("cold", 1)
        assert [cold[p][0] for p in ("pa", "pb", "pc")] == ["MISS"]*3
        owned = {sym for sym in symbols(cold, "pa") if "pick__mono" in sym}
        assert owned and not owned.intersection(symbols(cold, "pc")), cold
        warm = build("cold", 4)
        assert all(warm[p] == ("HIT", k) for p, (_, k) in cold.items())
        producer("pick(1, 3)")
        same = build("cold", 4)
        assert same["pa"][0] == "MISS" and same["pb"] == warm["pb"] and same["pc"] == warm["pc"]
        producer("1")
        changed = build("cold", 4)
        assert changed["pa"][0] == changed["pc"][0] == "MISS" and changed["pb"] == warm["pb"]
        assert owned <= symbols(changed, "pc") and not owned.intersection(symbols(changed, "pa"))
        run("cache", "clear")
        assert not list((d / "cold/sig").glob("*.monos"))

    # Independent leaf starts the pool. Force multiple slices in the consumer.
    producer("pick(1, 2)")
    package("side", [], 'pub fn zero() -> Int { 0 }\n//' + "z"*2048 + "\n")
    package("app", ["pc", "side"], '''import "pc"
import "side"
pub fn main() -> Int { pc::calc() + side::zero() - 42 }
test "calc" { if pc::calc() != 42 { panic("calc") } }
''')
    for i in range(48):
        (d / "pc" / f"f{i}.pion").write_text(f"pub fn f{i}() -> Int {{ {i} }}\n")
    build("serial", 1, "app")
    binary = (d / "bin").read_bytes()
    build("spawn", 4, "app", PION_NO_FORK_EMIT="1", PION_WS_PAR_MIN_PKG_BYTES="1")
    assert (d / "bin").read_bytes() == binary
    build("verify", 4, "app", PION_VERIFY_MONO_CANON="1")
    assert not list((d / "verify/sig").glob("*.monos"))
    build("fork", 4, "app")
    assert (d / "bin").read_bytes() == binary
    for i in range(2):
        log = run("test", "--release", "--write-reach", d / "reach.json", d / "app")
        assert "pkg=pc REBUILD_REACH" in log
        files = list((d / "fork/ssa").glob("*.reach"))
        assert files
        for path in files:
            path.unlink()
print("PASS upstream monos")
PY
