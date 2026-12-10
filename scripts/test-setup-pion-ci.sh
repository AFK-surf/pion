#!/bin/sh
# Unit tests for .github/actions/setup-pion/setup-pion-ci.py (POSIX sh + Python 3 stdlib).
# Runs on Linux, macOS and Windows (Git Bash / MSYS2 with a native Windows Python).
#
# Usage: sh scripts/test-setup-pion-ci.sh
#        PION_TEST_REAL_PIONC=<pionc> sh scripts/test-setup-pion-ci.sh   # + contract check against a real pionc
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
exec python3 - "$ROOT/.github/actions/setup-pion/setup-pion-ci.py" <<'PYEOF'
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

SCRIPT = os.path.abspath(sys.argv[1])
PY = sys.executable
WIN = os.name == "nt"
FAILS = []
PASSED = 0
DAY = "2026-12-10"


def check(name, cond, detail=""):
    global PASSED
    if cond:
        PASSED += 1
    else:
        FAILS.append(f"{name}: {detail}")


def read_kv(path):
    out = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.rstrip("\n")
                if "=" in line:
                    k, v = line.split("=", 1)
                    out[k] = v
    return out


def write(path, data=b"x", mtime=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    if mtime is not None:
        os.utime(path, (mtime, mtime))


REAL_PIONC = os.environ.get("PION_TEST_REAL_PIONC", "")
# Toolchain variables a real pionc needs (qbe, runtime); mocks must not see them.
TOOLCHAIN_ENV = ("PION_QBE", "PION_RT_LIB", "PION_RT_CLI_LIB", "PION_SIMD_RT_LIB", "PION_WASM_RT", "PION_STD_DIR")


class Run:
    def __init__(self, tmp, sub, env_extra, inputs=None, argv=(), keep_toolchain_env=False):
        env_extra = dict(env_extra)
        self.dir = tempfile.mkdtemp(dir=tmp, prefix=f"{sub}-")
        self.genv = os.path.join(self.dir, "github_env")
        self.gout = os.path.join(self.dir, "github_output")
        self.gpath = os.path.join(self.dir, "github_path")
        cwd = env_extra.pop("_CWD", tmp)
        e = dict(os.environ)
        for k in list(e):
            if keep_toolchain_env and k in TOOLCHAIN_ENV:
                continue
            if k.startswith(("PION_", "GITHUB_", "RUNNER_", "JOB_START")) or k in ("CC", "ImageVersion"):
                del e[k]
        e.update({
            "RUNNER_TEMP": os.path.join(self.dir, "runner_temp"),
            "RUNNER_OS": "Linux",
            "RUNNER_ARCH": "X64",
            "GITHUB_ENV": self.genv,
            "GITHUB_OUTPUT": self.gout,
            "GITHUB_PATH": self.gpath,
            "GITHUB_JOB": "linux",
            "GITHUB_REF": "refs/heads/main",
            "PION_SETUP_UTC_DAY": DAY,
        })
        os.makedirs(e["RUNNER_TEMP"], exist_ok=True)
        for k, v in (inputs or {}).items():
            e["PION_SETUP_IN_" + k.upper().replace("-", "_")] = v
        e.update(env_extra)
        self.env = e
        self.proc = subprocess.run([PY, SCRIPT, sub, *argv], env=e, cwd=cwd, capture_output=True, text=True)
        self.out = read_kv(self.gout)
        self.genv_kv = read_kv(self.genv)
        self.log = self.proc.stdout + self.proc.stderr


def restore(tmp, ws, inputs, keep_toolchain_env=False, **env_extra):
    env_extra.setdefault("_CWD", ws)
    base = {"locks": "**/pion.lock"}
    base.update(inputs)
    return Run(tmp, "restore", env_extra, base, keep_toolchain_env=keep_toolchain_env)


def save_env(r, **extra):
    """Environment a later `mode: save` step sees after `restore` + `record-hits`."""
    e = dict(r.genv_kv)
    e.setdefault("PION_SETUP_CAS_HIT", "false")
    e.setdefault("PION_SETUP_GIT_HIT", "false")
    e["JOB_START_EPOCH"] = "1000"
    e["PION_SETUP_NOW"] = "1060"
    e.update(extra)
    return e


MOCK_SRC = r'''
import json, os, sys
cfg = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "mock.json")))
args = sys.argv[1:]
if cfg.get("log"):
    with open(cfg["log"], "a") as f:
        f.write(json.dumps({"argv": args, "PION_RT_LIB": os.environ.get("PION_RT_LIB", "")}) + "\n")
if args[:2] == ["cache", "key"] and cfg.get("key") is not None:
    print("note: noise line before the JSON")
    print(cfg["key"])
    sys.exit(cfg.get("key_rc", 0))
if args[:2] == ["cache", "pack-ci"] and cfg.get("key") is not None:
    print(json.dumps({"ok": cfg.get("pack_ok", True), "action": "pack-ci", "before_bytes": 10, "after_bytes": 5}))
    sys.exit(cfg.get("pack_rc", 0))
print("error: unknown cache subcommand", file=sys.stderr)
sys.exit(1)
'''


def mock_pionc(d, key=None, key_rc=0, pack_rc=0, pack_ok=True, log=None):
    """A pionc stand-in: `cache key` prints `key` (or fails like an old pionc), `cache pack-ci` logs argv."""
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "mock.py"), "w") as f:
        f.write(MOCK_SRC)
    with open(os.path.join(d, "mock.json"), "w") as f:
        json.dump({"key": key, "key_rc": key_rc, "pack_rc": pack_rc, "pack_ok": pack_ok, "log": log}, f)
    if WIN:
        path = os.path.join(d, "pionc.cmd")
        with open(path, "w", newline="\r\n") as f:
            f.write(f'@"{PY}" "{os.path.join(d, "mock.py")}" %*\n')
    else:
        path = os.path.join(d, "pionc")
        with open(path, "w") as f:
            f.write(f'#!/bin/sh\nexec "{PY}" "{os.path.join(d, "mock.py")}" "$@"\n')
        os.chmod(path, 0o755)
    return path


def logged(path):
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [json.loads(ln) for ln in f if ln.strip()]


with tempfile.TemporaryDirectory(prefix="setup-pion-ci-test-") as tmp:
    ws = os.path.join(tmp, "ws")
    write(os.path.join(ws, "pion.lock"), b"lock-v1\n")
    write(os.path.join(ws, "pkgs", "a", "pion.lock"), b"lock-a\n")
    old_pionc = mock_pionc(os.path.join(tmp, "tc", "bin"))
    rt = os.path.join(tmp, "tc", "lib", "libpionrt.a")
    write(rt, b"rt-v1")
    empty_path = os.path.join(tmp, "empty-path")
    os.makedirs(empty_path)

    # 1. Built-in fallback keys (old pionc without `cache key`), decoupled PION_GIT_CACHE_DIR
    r1 = restore(tmp, ws, {"pionc": old_pionc, "cc": "none"}, PION_CACHE_DIR=os.path.join(tmp, "custom-cas"))
    check("fallback.rc", r1.proc.returncode == 0, r1.log)
    o = r1.out
    check("fallback.source", o.get("key-source") == "builtin", o)
    check("fallback.cas_prefix", o.get("cas-restore-prefix", "").startswith("pion-cas-linux-linux-x64-"), o)
    check("fallback.cc_none", o.get("cas-restore-prefix", "").endswith("-cc-none-"), o)
    check("fallback.lock_prefix_extends_prefix", o.get("cas-lock-prefix", "").startswith(o.get("cas-restore-prefix", "?")), o)
    check("fallback.cas_key_day_bucket", o.get("cas-key") == o.get("cas-lock-prefix", "?") + DAY, o)
    check("fallback.git_key", o.get("git-key", "").startswith("pion-git-linux-x64-") and o.get("git-key", "").startswith(o.get("git-restore-prefix", "?")), o)
    check("fallback.cas_dir_from_env", o.get("cas-dir") == os.path.join(tmp, "custom-cas"), o)
    ge = r1.genv_kv
    check("fallback.exports_cache_dir", ge.get("PION_CACHE_DIR") == os.path.join(tmp, "custom-cas"), ge)
    gdir = ge.get("PION_GIT_CACHE_DIR", "")
    check("fallback.exports_git_dir", gdir and not gdir.startswith(ge.get("PION_CACHE_DIR", "") + os.sep), ge)
    check("fallback.git_dir_exists", os.path.isdir(gdir), gdir)
    check("fallback.locks", ge.get("PION_SETUP_LOCKS") == "pion.lock,pkgs/a/pion.lock", ge)
    check("fallback.save_handoff", all(ge.get(k) for k in ("PION_SETUP_CAS_KEY", "PION_SETUP_GIT_KEY", "PION_SETUP_CAS_DIR", "PION_SETUP_GIT_DIR")), ge)
    check("fallback.start_epoch_fallback", ge.get("PION_SETUP_START_EPOCH", "").isdigit(), ge)
    r1b = restore(tmp, ws, {"pionc": old_pionc, "cc": "none"}, JOB_START_EPOCH="1234")
    check("restore.no_start_fallback_with_epoch", "PION_SETUP_START_EPOCH" not in r1b.genv_kv, r1b.genv_kv)
    r1c = restore(tmp, ws, {"pionc": old_pionc, "cc": "none"}, PION_SETUP_UTC_DAY="2026-12-11")
    check("daybucket.new_day_new_key", r1c.out.get("cas-key") != o.get("cas-key") and r1c.out.get("cas-lock-prefix") == o.get("cas-lock-prefix"), (r1c.out, o))
    check("daybucket.git_key_same", r1c.out.get("git-key") == o.get("git-key"), r1c.out)

    # 2. ImageVersion rotation never changes the keys (macOS too, cc_abi from cc --version)
    keys = []
    for iv in ("20261201.1", "20261208.4"):
        r = restore(tmp, ws, {"pionc": old_pionc}, ImageVersion=iv, RUNNER_OS="macOS", RUNNER_ARCH="ARM64")
        check(f"imagever.rc.{iv}", r.proc.returncode == 0, r.log)
        keys.append((r.out.get("cas-key"), r.out.get("git-key")))
        check(f"imagever.no_image_in_key.{iv}", iv not in r.out.get("cas-key", ""), r.out)
    check("imagever.invariant", keys[0] == keys[1] and keys[0][0], keys)
    check("imagever.macos_arch", (keys[0][0] or "").startswith("pion-cas-linux-darwin-arm64-"), keys)

    # 3. libpionrt.a change invalidates the CAS prefix, not the git key
    write(rt, b"rt-v2")
    r3 = restore(tmp, ws, {"pionc": old_pionc, "cc": "none"})
    check("rtlib.cas_prefix_changes", r3.out.get("cas-restore-prefix") != o.get("cas-restore-prefix"), (r3.out, o))
    check("rtlib.git_key_same", r3.out.get("git-key") == o.get("git-key"), (r3.out, o))
    write(rt, b"rt-v1")

    # 4. Lock change: same CAS restore prefix (warm CAS), new lock prefix, CAS and git keys
    write(os.path.join(ws, "pion.lock"), b"lock-v2\n")
    r4 = restore(tmp, ws, {"pionc": old_pionc, "cc": "none"})
    check("locks.prefix_same", r4.out.get("cas-restore-prefix") == o.get("cas-restore-prefix"), (r4.out, o))
    check("locks.lock_prefix_changes", r4.out.get("cas-lock-prefix") != o.get("cas-lock-prefix"), (r4.out, o))
    check("locks.git_key_changes", r4.out.get("git-key") != o.get("git-key"), (r4.out, o))
    write(os.path.join(ws, "pion.lock"), b"lock-v1\n")

    # 5. Explicit pion-id, missing pionc, same dirs
    r5 = restore(tmp, ws, {"pion-id": "abc123/rev", "cc": "none"}, PATH=empty_path)
    check("pionid.rc", r5.proc.returncode == 0, r5.log)
    check("pionid.used", "-abc123-rev-" in r5.out.get("cas-key", ""), r5.out)
    r5b = restore(tmp, ws, {"cc": "none"}, PATH=empty_path)
    check("nopionc.fail_closed", r5b.proc.returncode == 1 and "no `pionc`" in r5b.log, r5b.log)
    r5c = restore(tmp, ws, {"pionc": old_pionc, "cas-dir": os.path.join(tmp, "same"), "git-dir": os.path.join(tmp, "same")})
    check("samedir.fail_closed", r5c.proc.returncode == 1, r5c.log)

    # 6. Delegation to `pionc cache key --json` (pillar-1 contract)
    new_log = os.path.join(tmp, "new-pionc.log")
    key_doc = {
        "ok": True, "prefix": "pion-cas", "slot": "linux", "os_arch": "linux-x64", "pion_id": "p1",
        "cc_abi": "c1", "locks_hash": "l1", "key": "pion-cas-linux-linux-x64-p1-c1-l1",
        "restore_prefix": "pion-cas-linux-linux-x64-p1-c1-",
    }
    new_pionc = mock_pionc(os.path.join(tmp, "tc-new"), key=json.dumps(key_doc), log=new_log)
    r6 = restore(tmp, ws, {"pionc": new_pionc, "slot": "linux"})
    check("delegate.rc", r6.proc.returncode == 0, r6.log)
    check("delegate.source", r6.out.get("key-source") == "pionc", r6.out)
    check("delegate.cas_key", r6.out.get("cas-key") == f"pion-cas-linux-linux-x64-p1-c1-l1-{DAY}", r6.out)
    check("delegate.lock_prefix", r6.out.get("cas-lock-prefix") == "pion-cas-linux-linux-x64-p1-c1-l1-", r6.out)
    check("delegate.restore_prefix", r6.out.get("cas-restore-prefix") == "pion-cas-linux-linux-x64-p1-c1-", r6.out)
    check("delegate.git_keys", r6.out.get("git-key") == "pion-git-linux-x64-l1" and r6.out.get("git-restore-prefix") == "pion-git-linux-x64-", r6.out)
    calls = logged(new_log)
    check(
        "delegate.argv",
        calls and calls[-1]["argv"] == ["cache", "key", "--slot", "linux", "--prefix", "pion-cas", "--locks", "pion.lock,pkgs/a/pion.lock", "--json"],
        calls,
    )
    r6c = restore(tmp, ws, {"pionc": new_pionc, "slot": "linux", "cc": "clang", "rt-lib": rt})
    calls = logged(new_log)
    check("delegate.explicit_cc", calls[-1]["argv"][-3:] == ["--cc", "clang", "--json"], calls[-1])
    check("delegate.rt_lib_env", calls[-1]["PION_RT_LIB"] == os.path.abspath(rt), calls[-1])
    n_before = len(logged(new_log))
    r6d = restore(tmp, ws, {"pionc": new_pionc, "pion-id": "rev1"})
    check("delegate.pion_id_builtin", r6d.out.get("key-source") == "builtin" and len(logged(new_log)) == n_before, r6d.out)
    r6e = restore(tmp, ws, {"pionc": new_pionc, "cc": "none"})
    check("delegate.cc_none_builtin", r6e.out.get("key-source") == "builtin" and len(logged(new_log)) == n_before, r6e.out)
    os.remove(os.path.join(ws, "pkgs", "a", "pion.lock"))
    os.rename(os.path.join(ws, "pion.lock"), os.path.join(ws, "pion.lock.bak"))
    restore(tmp, ws, {"pionc": new_pionc})
    check("delegate.no_locks_no_flag", "--locks" not in logged(new_log)[-1]["argv"], logged(new_log)[-1])
    os.rename(os.path.join(ws, "pion.lock.bak"), os.path.join(ws, "pion.lock"))
    write(os.path.join(ws, "pkgs", "a", "pion.lock"), b"lock-a\n")
    for name, bad in (
        ("incomplete", json.dumps({"ok": True, "key": "only"})),
        ("not_ok", json.dumps(dict(key_doc, ok=False))),
        ("old_schema", json.dumps({"cas_key": "a", "cas_restore_prefix": "b", "git_key": "c", "git_restore_prefix": "d"})),
        ("not_json", "pion-cas-linux-key"),
    ):
        bad_pionc = mock_pionc(os.path.join(tmp, f"tc-bad-{name}"), key=bad)
        rb = restore(tmp, ws, {"pionc": bad_pionc, "cc": "none-not"})
        check(f"delegate.{name}_falls_back", rb.proc.returncode == 0 and rb.out.get("key-source") == "builtin", rb.log)

    # Shared CAS/git trees for the save tests
    def seed_cache(base):
        cas = os.path.join(base, "cas")
        git = os.path.join(base, "git")
        for rel in (
            "ssa/unit.ssa", "obj/a.o", "obj/a.o.tmp.77", "testbin/t1", "testmeta/m.tsv", "bin/b1",
            "pins/p", "ssa_tmp/s", "ws_stage/w", "priv_obj/o", "inflight/i", ".pion_ld.1.2/x", ".pion_ws.3.4",
            ".reaping.5", "git/repos/r", "git/trash/t", "git/repos-v2/r2", "index.tsv",
        ):
            write(os.path.join(cas, rel))
        for rel in (
            "repos/r", "repos-v2/r2", "trash/t", "checkouts/c/f", "checkouts/c/src/keep.tmp.1",
            "checkouts/c.tmp.1/f", "sparse/s/f", "pins/x.pin", "top.tmp.9",
        ):
            write(os.path.join(git, rel))
        return cas, git

    def restore_for_save(sub_base, pionc=old_pionc, **env_extra):
        cas, git = seed_cache(sub_base)
        r = restore(tmp, ws, {"pionc": pionc, "cas-dir": cas, "git-dir": git, "cc": "none"}, **env_extra)
        return r, cas, git

    # 7. PR runs never save (and never pack)
    r7, cas7, git7 = restore_for_save(os.path.join(tmp, "s7"))
    s7 = Run(tmp, "save", save_env(r7, GITHUB_REF="refs/pull/12/merge"))
    check("pr.rc", s7.proc.returncode == 0, s7.log)
    check("pr.skip", s7.out.get("save-cas") == "false" and s7.out.get("save-git") == "false", s7.out)
    check("pr.reason", "refs/pull/12/merge" in s7.out.get("skip-reason", ""), s7.out)
    check("pr.no_pack", os.path.exists(os.path.join(cas7, "ssa_tmp", "s")), "pack ran on PR")
    s7b = Run(tmp, "save", save_env(r7, GITHUB_REF="refs/pull/12/merge"), {"save-on-pr": "true"})
    check("pr.save_on_pr", s7b.out.get("save-cas") == "true", s7b.out)

    # 8. Over budget: 1000 + 180 - 1150 = 30 s < 35 s reserve
    r8, cas8, _ = restore_for_save(os.path.join(tmp, "s8"))
    s8 = Run(tmp, "save", save_env(r8, PION_SETUP_NOW="1150"))
    check("budget.skip", s8.out.get("save-cas") == "false" and "budget" in s8.out.get("skip-reason", ""), s8.out)
    check("budget.no_pack", os.path.exists(os.path.join(cas8, "pins", "p")), "pack ran over budget")
    # Without JOB_START_EPOCH the restore step's PION_SETUP_START_EPOCH is the budget origin
    r8b, _, _ = restore_for_save(os.path.join(tmp, "s8b"), PION_SETUP_NOW="2000")
    e8b = {k: v for k, v in save_env(r8b, PION_SETUP_NOW="2060").items() if k != "JOB_START_EPOCH"}
    s8b = Run(tmp, "save", e8b)
    check("budget.start_fallback_saves", s8b.out.get("save-cas") == "true" and "restore step" in s8b.log, (s8b.out, s8b.log))
    s8c = Run(tmp, "save", dict(e8b, PION_SETUP_NOW="2170"))
    check("budget.start_fallback_over_budget", s8c.out.get("save-cas") == "false" and "budget" in s8c.out.get("skip-reason", ""), s8c.out)
    s8d = Run(tmp, "save", {k: v for k, v in e8b.items() if k != "PION_SETUP_START_EPOCH"})
    check("budget.no_epoch_warns_and_skips", s8d.out.get("save-cas") == "false" and "::warning" in s8d.log, (s8d.out, s8d.log))

    # 9. Missing keys (no restore in this job) fail closed
    s9 = Run(tmp, "save", {"JOB_START_EPOCH": "1000", "PION_SETUP_NOW": "1010"})
    check("nokey.fail_closed", s9.proc.returncode == 1 and "mode: restore" in s9.log, s9.log)
    s9b = Run(tmp, "save", save_env(r8, PION_SETUP_CAS_KEY=""))
    check("nokey.empty_cas_key", s9b.proc.returncode == 1, s9b.log)

    # 10. Default branch: built-in pack keeps ssa/ and live buckets, drops transient state
    r10, cas10, git10 = restore_for_save(os.path.join(tmp, "s10"))
    s10 = Run(tmp, "save", save_env(r10))
    check("pack.rc", s10.proc.returncode == 0, s10.log)
    check("pack.save", s10.out.get("save-cas") == "true" and s10.out.get("save-git") == "true", s10.out)
    check("pack.outputs", s10.out.get("cas-dir") == cas10 and s10.out.get("git-key") == r10.out.get("git-key"), s10.out)
    for rel in ("ssa/unit.ssa", "obj/a.o", "testbin/t1", "testmeta/m.tsv", "bin/b1", "index.tsv"):
        check(f"pack.keeps.cas/{rel}", os.path.exists(os.path.join(cas10, rel)), rel)
    for rel in ("pins", "ssa_tmp", "ws_stage", "priv_obj", "inflight", ".pion_ld.1.2", ".pion_ws.3.4", ".reaping.5", "obj/a.o.tmp.77", "git/repos", "git/trash", "git/repos-v2"):
        check(f"pack.drops.cas/{rel}", not os.path.lexists(os.path.join(cas10, rel)), rel)
    for rel in ("checkouts/c/f", "checkouts/c/src/keep.tmp.1", "sparse/s/f", "pins/x.pin"):
        check(f"pack.keeps.git/{rel}", os.path.exists(os.path.join(git10, rel)), rel)
    for rel in ("repos", "repos-v2", "trash", "checkouts/c.tmp.1", "top.tmp.9"):
        check(f"pack.drops.git/{rel}", not os.path.lexists(os.path.join(git10, rel)), rel)
    check("pack.report_bytes", '"before_bytes"' in s10.log and '"after_bytes"' in s10.log and '"source": "builtin"' in s10.log, s10.log)

    # 10b. Optional drops + LRU eviction by mtime
    r10b, cas10b, _ = restore_for_save(os.path.join(tmp, "s10b"))
    for i, mt in enumerate((100, 300, 200)):
        write(os.path.join(cas10b, "obj", f"big{i}.o"), b"\0" * (600 * 1024), mtime=mt)
    write(os.path.join(cas10b, "ssa", "unit.syms"), b"f 0 main\n")
    s10b = Run(tmp, "save", save_env(r10b), {"drop-ssa": "true", "drop-testbin": "true", "drop-bin": "true", "max-mb": "1"})
    check("lru.rc", s10b.proc.returncode == 0, s10b.log)
    ssa10b = sorted(os.listdir(os.path.join(cas10b, "ssa"))) if os.path.isdir(os.path.join(cas10b, "ssa")) else []
    check("lru.drop_ssa_keeps_syms", ssa10b == ["unit.syms"], ssa10b)
    check("lru.drop_testbin", not os.path.exists(os.path.join(cas10b, "testbin")) and not os.path.exists(os.path.join(cas10b, "testmeta")), "testbin/testmeta kept")
    check("lru.drop_bin", not os.path.exists(os.path.join(cas10b, "bin")), "bin kept")
    check("lru.evicts_oldest", not os.path.exists(os.path.join(cas10b, "obj", "big0.o")) and not os.path.exists(os.path.join(cas10b, "obj", "big2.o")), os.listdir(os.path.join(cas10b, "obj")))
    check("lru.keeps_newest", os.path.exists(os.path.join(cas10b, "obj", "big1.o")), os.listdir(os.path.join(cas10b, "obj")))
    s10c = Run(tmp, "save", save_env(r10b), {"max-mb": "-1"})
    check("lru.bad_max_mb", s10c.proc.returncode == 1, s10c.log)

    # 11. Hit guards
    r11, _, _ = restore_for_save(os.path.join(tmp, "s11"))
    s11 = Run(tmp, "save", save_env(r11, PION_SETUP_CAS_HIT="true", PION_SETUP_GIT_HIT="true"))
    check("hit.both_skip", s11.out.get("save-cas") == "false" and s11.out.get("save-git") == "false" and "exact cache hit" in s11.out.get("skip-reason", ""), s11.out)
    s11b = Run(tmp, "save", save_env(r11, PION_SETUP_CAS_HIT="false", PION_SETUP_GIT_HIT="true"))
    check("hit.git_only_hit", s11b.out.get("save-cas") == "true" and s11b.out.get("save-git") == "false", s11b.out)
    # 11c. No git dependencies: an empty (or transient-only) git cache dir is never saved
    r11c, cas11c, git11c = restore_for_save(os.path.join(tmp, "s11c"))
    shutil.rmtree(git11c)
    write(os.path.join(git11c, "repos-v2", "r2"))  # dropped by the pack, leaving no regular file
    s11c = Run(tmp, "save", save_env(r11c))
    check("emptygit.rc", s11c.proc.returncode == 0, s11c.log)
    check("emptygit.skip_git", s11c.out.get("save-cas") == "true" and s11c.out.get("save-git") == "false" and s11c.out.get("skip-reason") == "", s11c.out)
    check("emptygit.log", "git cache dir empty; skipping git cache save" in s11c.log, s11c.log)
    shutil.rmtree(git11c)
    s11d = Run(tmp, "save", save_env(r11c))
    check("emptygit.missing_dir", s11d.proc.returncode == 0 and s11d.out.get("save-git") == "false" and s11d.out.get("save-cas") == "true", (s11d.out, s11d.log))
    s11e = Run(tmp, "save", save_env(r11c, PION_SETUP_CAS_HIT="true"))
    check("emptygit.cas_hit_reason", s11e.out.get("save-cas") == "false" and s11e.out.get("save-git") == "false" and "git cache dir empty" in s11e.out.get("skip-reason", ""), s11e.out)
    check("emptygit.cas_hit_no_pack", "setup-pion: pack" not in s11e.log, s11e.log)
    write(os.path.join(git11c, "repos-v2", "r2"))  # transient only: empty once packed
    s11g = Run(tmp, "save", save_env(r11c, PION_SETUP_CAS_HIT="true"))
    check("emptygit.cas_hit_transient_packs", "setup-pion: pack" in s11g.log and not os.path.lexists(os.path.join(git11c, "repos-v2")), s11g.log)
    check("emptygit.cas_hit_transient_reason", s11g.out.get("save-cas") == "false" and s11g.out.get("save-git") == "false" and s11g.out.get("skip-reason") == "exact CAS hit and git cache dir empty", s11g.out)
    write(os.path.join(git11c, "checkouts", "c", "f"))
    s11f = Run(tmp, "save", save_env(r11c))
    check("emptygit.nonempty_saves", s11f.out.get("save-git") == "true" and "git cache dir empty" not in s11f.log, (s11f.out, s11f.log))
    rh = Run(tmp, "record-hits", {"PION_SETUP_CAS_HIT_RAW": "true", "PION_SETUP_GIT_HIT_RAW": ""})
    check("hit.record", rh.genv_kv.get("PION_SETUP_CAS_HIT") == "true" and rh.genv_kv.get("PION_SETUP_GIT_HIT") == "false", rh.genv_kv)

    # 12. Delegation to `pionc cache pack-ci --json`
    pack_log = os.path.join(tmp, "pack.log")
    pack_pionc = mock_pionc(os.path.join(tmp, "tc-pack"), key=json.dumps(key_doc), log=pack_log)
    r12, cas12, git12 = restore_for_save(os.path.join(tmp, "s12"), pionc=pack_pionc)
    s12 = Run(tmp, "save", save_env(r12), {"drop-ssa": "true", "drop-testbin": "true", "max-mb": "64"})
    check("packci.rc", s12.proc.returncode == 0, s12.log)
    calls = [c["argv"] for c in logged(pack_log) if c["argv"][:2] == ["cache", "pack-ci"]]
    check(
        "packci.argv",
        calls and calls[-1] == ["cache", "pack-ci", "--cache-dir", cas12, "--git-dir", git12, "--locks", "pion.lock,pkgs/a/pion.lock", "--drop-ssa", "--drop-testbin", "--max-mb", "64", "--json"],
        calls,
    )
    check("packci.no_builtin", os.path.exists(os.path.join(cas12, "ssa_tmp", "s")), "built-in pack also ran")
    # 12a. `working-set: true` passes the restore step's time as `--used-since`
    r12w, cas12w, git12w = restore_for_save(os.path.join(tmp, "s12w"), pionc=pack_pionc, PION_SETUP_NOW="1005")
    check("workingset.restore_epoch", r12w.genv_kv.get("PION_SETUP_RESTORE_EPOCH") == "1005", r12w.genv_kv)
    s12w = Run(tmp, "save", save_env(r12w), {"working-set": "true"})
    calls_w = [c["argv"] for c in logged(pack_log) if c["argv"][:2] == ["cache", "pack-ci"]]
    check(
        "workingset.argv",
        s12w.proc.returncode == 0 and calls_w and calls_w[-1] == ["cache", "pack-ci", "--cache-dir", cas12w, "--git-dir", git12w, "--locks", "pion.lock,pkgs/a/pion.lock", "--used-since", "1005", "--json"],
        calls_w,
    )
    s12d = Run(tmp, "save", save_env(r12w))
    calls_d = [c["argv"] for c in logged(pack_log) if c["argv"][:2] == ["cache", "pack-ci"]]
    check("workingset.off_by_default", s12d.proc.returncode == 0 and calls_d and "--used-since" not in calls_d[-1], calls_d)
    check("packci.source", '"source": "pionc"' in s12.log, s12.log)
    for name, kw in (("rc", {"pack_rc": 1}), ("not_ok", {"pack_ok": False})):
        fail_pionc = mock_pionc(os.path.join(tmp, f"tc-packfail-{name}"), key=json.dumps(key_doc), **kw)
        r12b, cas12b, _ = restore_for_save(os.path.join(tmp, f"s12b-{name}"), pionc=fail_pionc)
        s12b = Run(tmp, "save", save_env(r12b))
        check(f"packci.{name}_falls_back", s12b.proc.returncode == 0 and not os.path.exists(os.path.join(cas12b, "ssa_tmp")) and os.path.exists(os.path.join(cas12b, "ssa", "unit.ssa")), s12b.log)
    # 12c. The built-in fallback never guesses a working set from file times
    r12c, cas12c, _ = restore_for_save(os.path.join(tmp, "s12c"))
    s12c = Run(tmp, "save", save_env(r12c), {"working-set": "true"})
    check(
        "workingset.builtin_keeps_all",
        s12c.proc.returncode == 0 and "built-in pack keeps the whole CAS" in s12c.log and os.path.exists(os.path.join(cas12c, "obj", "a.o")) and os.path.exists(os.path.join(cas12c, "ssa", "unit.ssa")),
        s12c.log,
    )

    # 13. Windows unzip shim
    r13 = restore(tmp, ws, {"pionc": old_pionc, "cc": "none", "win-unzip-shim": "true"}, RUNNER_OS="Windows", PATH=empty_path)
    check("shim.rc", r13.proc.returncode == 0, r13.log)
    shim_dir = os.path.join(r13.env["RUNNER_TEMP"], "pion-unzip-shim")
    gp = open(r13.gpath).read().split("\n") if os.path.exists(r13.gpath) else []
    check("shim.github_path", [x for x in gp if x] == [shim_dir], gp)
    check("shim.files", os.path.isfile(os.path.join(shim_dir, "unzip")) and os.path.isfile(os.path.join(shim_dir, "unzip.cmd")), os.listdir(shim_dir) if os.path.isdir(shim_dir) else "missing")
    if os.path.isfile(os.path.join(shim_dir, "unzip.cmd")):
        cmd_text = open(os.path.join(shim_dir, "unzip.cmd"), newline="").read()
        check("shim.cmd_native_paths", cmd_text == f'@"{PY}" "{os.path.join(shim_dir, "setup-pion-ci.py")}" unzip %*\r\n', repr(cmd_text))
    r13n = restore(tmp, ws, {"pionc": old_pionc, "cc": "none", "win-unzip-shim": "true"}, RUNNER_OS="Linux", PATH=empty_path)
    check("shim.linux_noop", not os.path.exists(r13n.gpath), "shim installed on Linux")
    r13o = restore(tmp, ws, {"pionc": old_pionc, "cc": "none", "win-unzip-shim": "false"}, RUNNER_OS="Windows", PATH=empty_path)
    check("shim.off_noop", not os.path.exists(r13o.gpath), "shim installed with input off")

    zdir = os.path.join(tmp, "zips")
    os.makedirs(zdir)
    good_zip = os.path.join(zdir, "good.zip")
    with zipfile.ZipFile(good_zip, "w") as zf:
        zf.writestr("pkg/", "")
        zf.writestr("pkg/a.txt", "hello")
        info = zipfile.ZipInfo("pkg/bin/tool")
        info.external_attr = (stat.S_IFREG | 0o755) << 16
        zf.writestr(info, "#!/bin/sh\n")

    # Windows exercises the real unzip.cmd through cmd.exe; POSIX runs the sh shim.
    shim = os.path.join(shim_dir, "unzip.cmd" if WIN else "unzip")

    def unzip(args):
        return subprocess.run([shim, *args], capture_output=True, text=True, cwd=zdir)

    u1 = unzip(["-q", "-d", "out1", "--", "good.zip"])
    check("unzip.extract", u1.returncode == 0 and os.path.isfile(os.path.join(zdir, "out1", "pkg", "a.txt")) and open(os.path.join(zdir, "out1", "pkg", "a.txt")).read() == "hello", u1.stderr)
    if not WIN:
        check("unzip.exec_bit", os.access(os.path.join(zdir, "out1", "pkg", "bin", "tool"), os.X_OK), "exec bit lost")
    u2 = unzip(["-q", "-d", "out1", "good.zip"])
    check("unzip.no_overwrite_without_o", u2.returncode == 1 and "exists" in u2.stderr, u2.stderr)
    u3 = unzip(["-qo", "-d", "out1", "good.zip"])
    check("unzip.overwrite_qo", u3.returncode == 0, u3.stderr)
    u4 = unzip(["-oq", "good.zip", "-d", "out2"])
    check("unzip.oq_after_archive", u4.returncode == 0 and os.path.isfile(os.path.join(zdir, "out2", "pkg", "a.txt")), u4.stderr)
    for bad in (["-x", "good.zip"], ["-l", "good.zip"], ["-qj", "good.zip"], ["--help"]):
        ub = unzip(bad)
        check(f"unzip.unknown_option.{bad[0]}", ub.returncode == 2 and "unsupported option" in ub.stderr, (ub.returncode, ub.stderr))
    um = unzip(["good.zip", "pkg/a.txt"])
    check("unzip.member_selection_rejected", um.returncode == 2, um.stderr)
    ud = unzip(["good.zip", "-d"])
    check("unzip.d_without_dir", ud.returncode == 2, ud.stderr)
    for i, evil_name in enumerate(("../evil.txt", "pkg/../../evil.txt", "/abs/evil.txt", "C:/evil.txt", "..\\evil.txt")):
        evil_zip = os.path.join(zdir, f"evil{i}.zip")
        with zipfile.ZipFile(evil_zip, "w") as zf:
            zf.writestr("ok.txt", "ok")
            zf.writestr(evil_name, "pwned")
        ue = unzip(["-o", "-d", "out3", f"evil{i}.zip"])
        check(f"unzip.zipslip.{evil_name}", ue.returncode == 3 and "refusing" in ue.stderr, (ue.returncode, ue.stderr))
        check(f"unzip.zipslip_nothing_written.{evil_name}", not os.path.exists(os.path.join(zdir, "evil.txt")) and not os.path.exists(os.path.join(zdir, "out3", "ok.txt")), "partial extraction")
    link_zip = os.path.join(zdir, "link.zip")
    with zipfile.ZipFile(link_zip, "w") as zf:
        info = zipfile.ZipInfo("lnk")
        info.external_attr = (stat.S_IFLNK | 0o777) << 16
        zf.writestr(info, "/etc/passwd")
    ul = unzip(["-o", "-d", "out4", "link.zip"])
    check("unzip.symlink_rejected", ul.returncode == 3, (ul.returncode, ul.stderr))
    os.makedirs(os.path.join(zdir, "out5"))
    try:
        os.symlink(tmp, os.path.join(zdir, "out5", "escape"), target_is_directory=True)
        have_symlink = True
    except (OSError, NotImplementedError):
        have_symlink = False  # unprivileged Windows
    if have_symlink:
        esc_zip = os.path.join(zdir, "esc.zip")
        with zipfile.ZipFile(esc_zip, "w") as zf:
            zf.writestr("escape/pwned.txt", "x")
        us = unzip(["-o", "-d", "out5", "esc.zip"])
        check("unzip.symlinked_dir_escape_rejected", us.returncode == 3 and not os.path.exists(os.path.join(tmp, "pwned.txt")), (us.returncode, us.stderr))
    shutil.rmtree(zdir, ignore_errors=True)

    # 14. Contract check against a real pionc (`pionc cache key` / `pionc cache pack-ci`, SPEC.md)
    if REAL_PIONC:
        real = os.path.abspath(REAL_PIONC)
        rws = os.path.join(tmp, "real-ws")
        os.makedirs(rws)
        rcas, rgit = os.path.join(tmp, "real", "cas"), os.path.join(tmp, "real", "git")
        bare = "0" * 63 + "1" + ".git"
        for rel in ("ssa/unit.ssa", "ssa/abc.ssa.tmp.99999", "ssa/.pion_ld.99999.5/w.ssa"):
            write(os.path.join(rcas, rel))
        write(os.path.join(rgit, "repos-v2", bare, "HEAD"), b"ref: refs/heads/main\n")
        # A reusable checkout survives pack-ci (the bare mirror does not), so the git cache is saved.
        write(os.path.join(rgit, "checkouts", "a" * 40, "pion.toml"), b"[package]\n")
        rr = restore(tmp, rws, {"pionc": real, "slot": "real", "cas-dir": rcas, "git-dir": rgit}, keep_toolchain_env=True)
        ro = rr.out
        check("real.restore_rc", rr.proc.returncode == 0, rr.log)
        check("real.key_source_pionc", ro.get("key-source") == "pionc", rr.log)
        check("real.restore_prefix_shape", ro.get("cas-restore-prefix", "").startswith("pion-cas-real-"), ro)
        check("real.lock_prefix", ro.get("cas-lock-prefix", "").startswith(ro.get("cas-restore-prefix", "?")) and ro.get("cas-lock-prefix", "").endswith("-none-"), ro)
        check("real.cas_key_day", ro.get("cas-key") == ro.get("cas-lock-prefix", "?") + DAY, ro)
        check("real.git_key", ro.get("git-key", "").startswith(ro.get("git-restore-prefix", "?")) and ro.get("git-key", "").endswith("-none"), ro)
        rr2 = restore(tmp, rws, {"pionc": real, "slot": "real", "cas-dir": rcas, "git-dir": rgit}, keep_toolchain_env=True, ImageVersion="20991231.9")
        check("real.image_version_invariant", rr2.out.get("cas-key") == ro.get("cas-key"), (rr2.out, ro))
        rs = Run(tmp, "save", save_env(rr), keep_toolchain_env=True)
        check("real.save_rc", rs.proc.returncode == 0, rs.log)
        check("real.pack_source_pionc", '"source": "pionc"' in rs.log and '"action": "pack-ci"' in rs.log, rs.log)
        check("real.save_outputs", rs.out.get("save-cas") == "true" and rs.out.get("save-git") == "true", rs.out)
        check("real.keeps_checkout", os.path.isfile(os.path.join(rgit, "checkouts", "a" * 40, "pion.toml")), rs.log)
        check("real.keeps_ssa", os.path.isfile(os.path.join(rcas, "ssa", "unit.ssa")), "ssa/unit.ssa removed")
        check("real.drops_tmp", not os.path.lexists(os.path.join(rcas, "ssa", "abc.ssa.tmp.99999")) and not os.path.lexists(os.path.join(rcas, "ssa", ".pion_ld.99999.5")), os.listdir(os.path.join(rcas, "ssa")))
        check("real.drops_bare_mirrors", not os.path.lexists(os.path.join(rgit, "repos-v2", bare)), rs.log)

if FAILS:
    for f in FAILS:
        print(f"FAIL: {f}", file=sys.stderr)
    print(f"test-setup-pion-ci: {len(FAILS)} failed, {PASSED} passed", file=sys.stderr)
    sys.exit(1)
print(f"PASS: test-setup-pion-ci.sh ({PASSED} checks, {'windows' if WIN else sys.platform}{', real pionc' if REAL_PIONC else ''})")
PYEOF
