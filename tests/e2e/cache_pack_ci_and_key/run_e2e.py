#!/usr/bin/env python3
"""Cross-platform (Windows CI) E2E for `pionc cache key` / `pionc cache pack-ci`.

Covers what the POSIX `run_e2e.sh` checks that is platform-sensitive:
  - `cache key`: byte-identical under different `ImageVersion`; a lockfile edit
    changes only `locks_hash`/`key`; empty `--locks` and missing lockfiles fail.
  - `pack-ci` removes cleared stage roots (`ssa_tmp/`, `ws_stage/` incl. their
    `.gc.lock`, which Windows can only unlink once unlocked) and transient
    `ssa/.pion_ld.*` / `ssa/*.tmp.*`, while Wasm32's `ssa/` entries stay and the
    next Wasm32 build is a 100% CAS hit with a byte-identical module.
  - `--locks` keeps a monorepo diamond (same commit reached as two `subdir`s)
    and in-repo `path` deps, and prunes an unreferenced checkout.

Usage: python3 tests/e2e/cache_pack_ci_and_key/run_e2e.py <pionc>
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time


def fail(msg):
    sys.exit("FAIL (cache_pack_ci_and_key.py): " + msg)


def run(pionc, args, cas, extra=None, check=True):
    env = os.environ.copy()
    env["PION_CACHE_DIR"] = cas
    if extra:
        env.update(extra)
    p = subprocess.run([pionc] + args, env=env, capture_output=True, text=True)
    if check and p.returncode != 0:
        fail("pionc %s exited %d\nstdout: %s\nstderr: %s" % (args, p.returncode, p.stdout, p.stderr))
    return p


def js(p):
    try:
        return json.loads(p.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        fail("not JSON: %r / %r" % (p.stdout, p.stderr))


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", newline="\n") as f:
        f.write(text)


def mk_co(git, rev, files=None):
    co = os.path.join(git, "checkouts", rev)
    write(os.path.join(co, "src", "lib.pion"), "pub fn f() -> Int {\n  1\n}\n")
    write(co + ".ro", "1\n")
    for rel, text in (files or {}).items():
        write(os.path.join(co, rel), text)


def main():
    pionc = os.path.abspath(sys.argv[1])
    tmp = tempfile.mkdtemp()
    try:
        cas = os.path.join(tmp, "cas")
        work = os.path.join(tmp, "w")
        os.makedirs(work)

        # --- cache key ---------------------------------------------------
        lock_a = os.path.join(work, "a.lock")
        write(lock_a, "lock-a\n")
        k1 = run(pionc, ["cache", "key", "--json", "--locks", lock_a], cas, {"ImageVersion": "20240101.1"}).stdout
        k2 = run(pionc, ["cache", "key", "--json", "--locks", lock_a], cas, {"ImageVersion": "20991231.9"}).stdout
        if k1 != k2:
            fail("cache key depends on ImageVersion: %r vs %r" % (k1, k2))
        d1 = json.loads(k1)
        if not (d1["ok"] and d1["key"] == d1["restore_prefix"] + d1["locks_hash"]):
            fail("key layout: %r" % d1)
        if d1["os_arch"] not in ("linux-x64", "linux-arm64", "linux-riscv64", "darwin-arm64",
                                 "darwin-x64", "win32-x64", "win32-arm64"):
            fail("os_arch: %r" % d1)
        write(lock_a, "lock-a v2\n")
        d3 = js(run(pionc, ["cache", "key", "--json", "--locks", lock_a], cas))
        if d3["restore_prefix"] != d1["restore_prefix"] or d3["key"] == d1["key"]:
            fail("lock edit must change only locks_hash: %r vs %r" % (d1, d3))
        for bad in (["--locks", ""], ["--locks", os.path.join(work, "missing.lock")], ["--slot", "a b"]):
            p = run(pionc, ["cache", "key", "--json"] + bad, cas, check=False)
            if p.returncode == 0 or js(p)["ok"] is not False:
                fail("cache key accepted %r: %r" % (bad, p.stdout))
        print("[PASS] cache key")

        # --- Wasm32 ssa/ retention + stage roots -----------------------------
        wz = os.path.join(work, "wz")
        write(os.path.join(wz, "pion.toml"), '[package]\nname = "wz"\nversion = "0.1.0"\n')
        write(os.path.join(wz, "main.pion"), 'fn main(w : World) -> Unit {\n  io_println(w, "wasm ok")\n}\n')
        w1 = os.path.join(tmp, "w1.wasm")
        run(pionc, ["build", "--target", "wasm32", "-o", w1, wz], cas)
        ssa_dir = os.path.join(cas, "ssa")
        ssa_files = sorted(n for n in os.listdir(ssa_dir) if n.endswith(".ssa"))
        if not ssa_files:
            fail("wasm32 build left no ssa/ entries")
        os.makedirs(os.path.join(ssa_dir, ".pion_ld.99999.5"))
        write(os.path.join(ssa_dir, ".pion_ld.99999.5", "w.ssa"), "x")
        write(os.path.join(ssa_dir, "abc.ssa.tmp.1796000000000_0123456789ab"), "x")
        write(os.path.join(cas, "ssa_tmp", ".gc.lock"), "")
        write(os.path.join(cas, "ssa_tmp", ".pion_ws.99999.7", ".lock"), "")
        write(os.path.join(cas, "ssa_tmp", ".pion_ws.99999.7", "a.ssa"), "x")
        write(os.path.join(cas, "ws_stage", ".gc.lock"), "")
        write(os.path.join(cas, "ws_stage", ".pion_ws.99999.8", ".lock"), "")
        # The index is lost too (a run killed before it wrote it, a cache
        # restored without it) and every file an hour old: pack-ci adopts every
        # row back under the same key and size, and the rebuild below hits.
        idx_path = os.path.join(cas, "index.tsv")
        with open(idx_path) as f:
            idx_before = sorted(tuple(l.split("\t")[:2]) for l in f if l.strip())
        os.remove(idx_path)
        old = time.time() - 3600
        for d7, _, fs in os.walk(cas):
            for f7 in fs:
                os.utime(os.path.join(d7, f7), (old, old))
        d = js(run(pionc, ["cache", "pack-ci", "--json"], cas))
        print("pack-ci ->", json.dumps(d))
        with open(idx_path) as f:
            idx_after = sorted(tuple(l.split("\t")[:2]) for l in f if l.strip())
        if idx_after != idx_before or d["adopted_index_rows"] != len(idx_before):
            fail("lost index not adopted back: %r -> %r (%r)" % (idx_before, idx_after, d))
        for name in ("ssa_tmp", "ws_stage"):
            if os.path.exists(os.path.join(cas, name)):
                fail("pack-ci left %s/ (contents: %r)" % (name, os.listdir(os.path.join(cas, name))))
            if name not in d["removed_dirs"]:
                fail("removed_dirs lacks %s: %r" % (name, d))
        for rel in (".pion_ld.99999.5", "abc.ssa.tmp.1796000000000_0123456789ab"):
            if os.path.exists(os.path.join(ssa_dir, rel)):
                fail("pack-ci left ssa/%s" % rel)
        if sorted(n for n in os.listdir(ssa_dir) if n.endswith(".ssa")) != ssa_files:
            fail("default pack-ci touched Wasm32 ssa/ entries")
        w2 = os.path.join(tmp, "w2.wasm")
        p = run(pionc, ["build", "--target", "wasm32", "-o", w2, wz], cas, {"PION_CAS_TRACE": "1"})
        trace = p.stdout + p.stderr
        if " MISS " in trace or " HIT " not in trace:
            fail("wasm32 rebuild after pack-ci is not a 100%% CAS hit:\n" + trace)
        if open(w1, "rb").read() != open(w2, "rb").read():
            fail("wasm32 output changed after pack-ci")
        print("[PASS] pack-ci stage roots + wasm32 ssa/ retention")

        # --- --locks: monorepo diamond + path dep ------------------------------
        git = os.path.join(cas, "git")
        h40 = lambda s: hashlib.sha1(s.encode()).hexdigest()
        h64 = lambda s: hashlib.sha256(s.encode()).hexdigest()
        m, y, z, pp, x = h40("mono"), h64("yy"), h40("zz"), h64("pp"), h40("unref")
        dep = '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\n%s\n'
        mk_co(git, m, {
            "pkg_a/pion.toml": dep % ("pkg_a", 'y = { git = "https://example.invalid/y.git", rev = "%s" }\nc = { path = "../pkg_c" }' % y),
            "pkg_b/pion.toml": dep % ("pkg_b", 'z = { git = "https://example.invalid/z.git", rev = "%s" }' % z),
            "pkg_c/pion.toml": dep % ("pkg_c", 'p = { git = "https://example.invalid/p.git", rev = "%s" }' % pp),
        })
        mk_co(git, y, {"pion.toml": dep % ("y", 'b = { git = "https://example.invalid/mono.git", rev = "%s", subdir = "pkg_b" }' % m)})
        for r in (z, pp, x):
            mk_co(git, r)
        lock = os.path.join(work, "mono", "pion.lock")
        write(lock, '# pion.lock\nversion = 1\n\n[[package]]\nname = "pkg_a"\ngit = "https://example.invalid/mono.git"\nref = "rev:%s"\nrev = "%s"\nsubdir = "pkg_a"\n' % (m, m))
        p = run(pionc, ["cache", "pack-ci", "--json", "--locks", lock + "," + os.path.join(work, "nope.lock")], cas, check=False)
        if p.returncode == 0 or js(p)["ok"] is not False or not os.path.isdir(os.path.join(git, "checkouts", x)):
            fail("missing lockfile must fail closed before pruning: %r" % p.stdout)
        d = js(run(pionc, ["cache", "pack-ci", "--json", "--locks", lock], cas))
        print("pack-ci --locks ->", json.dumps(d))
        for r in (m, y, z, pp):
            if not os.path.isdir(os.path.join(git, "checkouts", r)):
                fail("--locks pruned referenced rev %s" % r)
        if os.path.exists(os.path.join(git, "checkouts", x)) or os.path.exists(os.path.join(git, "checkouts", x + ".ro")):
            fail("--locks kept the unreferenced rev")
        if d["kept_git_revs"] != 4 or d["pruned_git_revs"] != 1:
            fail("--locks counters: %r" % d)
        print("[PASS] pack-ci --locks monorepo diamond")

        print("[SUMMARY] cache_pack_ci_and_key.py passed")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
