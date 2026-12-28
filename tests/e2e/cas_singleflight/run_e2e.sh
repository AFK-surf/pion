#!/bin/sh
# Deterministic E2E for cross-process CAS flock singleflight (ZERO sleep)
# and cold parallel sibling dispatch behind a large un-stubbed ancestor.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF'
from __future__ import annotations
import errno
import fcntl
import json
import os
import platform
import select
import signal
import subprocess
import sys
import time

PIONC = sys.argv[1]
TMP = sys.argv[2]

SYS_NAME = platform.system()
MACH = platform.machine().lower()
IS_DIRECT_OBJ_HOST = (
    os.environ.get("PION_TEST_CAS_SF_FORCE_WASM") != "1"
    and (
        (SYS_NAME == "Darwin" and MACH in ("arm64", "aarch64"))
        or (SYS_NAME == "Linux" and MACH in ("x86_64", "amd64"))
    )
)
# Singleflight activates on prompt-publishing paths: direct-obj Native (--jobs >= 2)
# and Wasm32 (on all hosts). On non-direct-obj hosts (e.g. Linux ARM64), Tests 1/2/4
# exercise real per-key singleflight via `--target wasm32`.
SF_TARGET_ARGS = [] if IS_DIRECT_OBJ_HOST else ["--target", "wasm32"]
SF_EXT = ".bin" if IS_DIRECT_OBJ_HOST else ".wasm"
SF_TAG = "[cas-sf]" if IS_DIRECT_OBJ_HOST else "[cas-wasm-sf]"
CAS_TAG = "[cas]" if IS_DIRECT_OBJ_HOST else "[cas-wasm]"


def check_sf_output(out_path: str, expected_stdout: str) -> None:
    if IS_DIRECT_OBJ_HOST:
        got = subprocess.check_output([out_path], text=True).strip()
        assert got == expected_stdout, f"expected {expected_stdout!r}, got {got!r}"
    else:
        with open(out_path, "rb") as f:
            hdr = f.read(4)
        assert hdr == b"\x00asm" and os.path.getsize(out_path) > 64, (
            f"invalid wasm output at {out_path}"
        )


def write_file(path: str, content: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(content)


def read_fifo_line(fifo_path: str, proc: subprocess.Popen, timeout: float = 30.0) -> str:
    rfd = os.open(fifo_path, os.O_RDONLY | os.O_NONBLOCK)
    buf = b""
    deadline = time.monotonic() + timeout
    try:
        while b"\n" not in buf:
            if proc.poll() is not None and not buf:
                raise AssertionError(f"process exited early ({proc.returncode}) before signaling {fifo_path}")
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise AssertionError(f"timed out waiting for line on {fifo_path}")
            r, _, _ = select.select([rfd], [], [], min(0.1, rem))
            if r:
                try:
                    chunk = os.read(rfd, 256)
                except OSError as e:
                    if e.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                        continue
                    raise
                if chunk:
                    buf += chunk
        return buf.decode("utf-8", "replace").splitlines()[0]
    finally:
        os.close(rfd)


def build_shared_ws(root: str) -> None:
    write_file(os.path.join(root, "base", "pion.toml"), '[package]\nname = "base"\nversion = "0.1.0"\n')
    write_file(os.path.join(root, "base", "lib.pion"), "pub fn base_v(x : Int) -> Int { x + 10 }\n")
    write_file(
        os.path.join(root, "mid", "pion.toml"),
        '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "../base" }\n',
    )
    write_file(
        os.path.join(root, "mid", "lib.pion"),
        'import "base"\npub fn mid_v(x : Int) -> Int { base::base_v(x) * 2 }\n',
    )
    for app_name, delta in (("app_a", 1), ("app_b", 2)):
        write_file(
            os.path.join(root, app_name, "pion.toml"),
            f'[package]\nname = "{app_name}"\nversion = "0.1.0"\n\n[dependencies]\nmid = {{ path = "../mid" }}\n',
        )
        write_file(
            os.path.join(root, app_name, "main.pion"),
            'import "mid"\n'
            f'fn main(w : World) -> Unit {{\n'
            f'  io_println(w, "{app_name}=" + (mid::mid_v(5) + {delta}).to_string())\n'
            f'}}\n',
        )


# ---------------------------------------------------------------------------
# Test 1: FIFO-synchronized dual-process singleflight (P2 waits & hits CAS)
# ---------------------------------------------------------------------------
print(f"=== Test 1: Dual-process CAS flock singleflight (FIFO, zero sleep, mode={'native-direct-obj' if IS_DIRECT_OBJ_HOST else 'wasm32'}) ===")
ws1 = os.path.join(TMP, "ws1")
build_shared_ws(ws1)
cas1 = os.path.join(TMP, "cas1")
bdir1 = os.path.join(TMP, "barrier1")
os.makedirs(cas1, exist_ok=True)
os.makedirs(bdir1, exist_ok=True)
ready1 = os.path.join(bdir1, "ready.fifo")
release1 = os.path.join(bdir1, "release.fifo")
wait1 = os.path.join(bdir1, "wait.fifo")
for fp in (ready1, release1, wait1):
    os.mkfifo(fp)

out1_a = os.path.join(TMP, "a" + SF_EXT)
out1_b = os.path.join(TMP, "b" + SF_EXT)
env1 = dict(os.environ)
env1["PION_CACHE_DIR"] = cas1
env1["PION_CAS_TRACE"] = "1"
env1["PION_TEST_CAS_SF_BARRIER"] = bdir1
p1 = subprocess.Popen(
    [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", out1_a, os.path.join(ws1, "app_a")],
    env=env1,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
try:
    p1_pid = read_fifo_line(ready1, p1)
    print(f"  P1 acquired singleflight lock (pid={p1_pid})")

    env2 = dict(os.environ)
    env2["PION_CACHE_DIR"] = cas1
    env2["PION_CAS_TRACE"] = "1"
    env2["PION_TEST_CAS_SF_WAIT_FIFO"] = wait1
    m1_p2 = os.path.join(TMP, "m1_p2.jsonl")
    env2["PION_SCALE_METRICS_OUT"] = m1_p2
    p2 = subprocess.Popen(
        [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", out1_b, os.path.join(ws1, "app_b")],
        env=env2,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        p2_pid = read_fifo_line(wait1, p2)
        print(f"  P2 contended on per-key lock and entered blocking wait (pid={p2_pid})")
        wfd = os.open(release1, os.O_WRONLY)
        try:
            os.write(wfd, b"go\n")
        except BrokenPipeError:
            pass
        finally:
            os.close(wfd)
        out1, err1 = p1.communicate(timeout=60)
        out2, err2 = p2.communicate(timeout=60)
    except Exception:
        p2.kill()
        p2.wait()
        raise
except Exception:
    p1.kill()
    p1.wait()
    raise

if p1.returncode != 0:
    raise AssertionError(f"P1 failed ({p1.returncode}):\nstdout={out1}\nstderr={err1}")
if p2.returncode != 0:
    raise AssertionError(f"P2 failed ({p2.returncode}):\nstdout={out2}\nstderr={err2}")

check_sf_output(out1_a, "app_a=31")
check_sf_output(out1_b, "app_b=32")

if f"{SF_TAG} pkg=base WAIT" not in err2:
    raise AssertionError(f"expected P2 to log {SF_TAG} pkg=base WAIT; stderr2:\n{err2}")
if f"{SF_TAG} pkg=base HIT-AFTER-WAIT" not in err2:
    raise AssertionError(f"expected P2 to hit base after singleflight wait; stderr2:\n{err2}")
# After P1 immediately unlocks `base`, P1 and P2 race symmetrically for `mid`:
# exactly one process must compile `mid` (MISS) and the other must reuse it
# (HIT or HIT-AFTER-WAIT), proving zero duplicate compilation of `mid`.
p1_mid_miss = f"{CAS_TAG} pkg=mid MISS" in err1
p2_mid_miss = f"{CAS_TAG} pkg=mid MISS" in err2
p1_mid_hit = (f"{CAS_TAG} pkg=mid HIT" in err1) or (f"{SF_TAG} pkg=mid HIT-AFTER-WAIT" in err1) or (f"{SF_TAG} pkg=mid HIT-AFTER-LOCK" in err1)
p2_mid_hit = (f"{CAS_TAG} pkg=mid HIT" in err2) or (f"{SF_TAG} pkg=mid HIT-AFTER-WAIT" in err2) or (f"{SF_TAG} pkg=mid HIT-AFTER-LOCK" in err2)
if (int(p1_mid_miss) + int(p2_mid_miss)) != 1 or (int(p1_mid_hit) + int(p2_mid_hit)) != 1:
    raise AssertionError(
        f"expected exactly 1 MISS and 1 HIT/HIT-AFTER-WAIT on mid across (P1, P2); "
        f"p1_miss={p1_mid_miss} p2_miss={p2_mid_miss} p1_hit={p1_mid_hit} p2_hit={p2_mid_hit}\n"
        f"--- stderr1 ---\n{err1}\n--- stderr2 ---\n{err2}"
    )
p2_rows = [json.loads(ln) for ln in open(m1_p2, encoding="utf-8") if ln.strip()]
p2_dag = [r for r in p2_rows if r.get("phase") == "ws_dag"]
assert p2_dag and p2_dag[0]["sf_waits"] >= 1, f"expected sf_waits >= 1 in P2 metrics, got {p2_rows}"
mid_leader = "P1" if p1_mid_miss else "P2"
print(
    f"  Test 1 PASS: P2 waited on base lock (sf_waits={p2_dag[0]['sf_waits']}, "
    f"sf_wait_ms={p2_dag[0]['sf_wait_ms']}), got HIT-AFTER-WAIT on base + zero duplicate mid ({mid_leader} led)"
)


# Tests 1b / 1c: the window between a CAS miss and taking the key's lock. P2 is
# held right after its `mid` miss (PION_TEST_CAS_SF_MISS_PAUSE), before it takes
# the lock; P1 then builds and publishes `mid` and releases the lock; released,
# P2's lock comes without waiting, and it must find P1's `mid` under it, never
# compile `mid` a second time:
#   1b  plain `mid`: probed again under the lock (HIT-AFTER-LOCK);
#   1c  `mid` with a compile-time builtin (`pkg_version()`): its artifacts are
#       under `K1` while P2 missed and locked `K0`, so P2 re-resolves the key from
#       the requests P1 recorded (REDIRECT-AFTER-LOCK) and hits under `K1`;
#   1d  as 1c, but P1's `K1` artifacts are lost after it recorded the requests
#       (killed in between): P2 redirects to `K1`, misses, builds and publishes it.
# `base` is warmed first (through an app that needs only it), so neither process
# holds another key's lock while P2 is held.
def window_case(label: str, embed: bool, lost_k1: bool = False) -> None:
    ws = os.path.join(TMP, "ws" + label)
    build_shared_ws(ws)
    write_file(os.path.join(ws, "app_c", "pion.toml"),
               '[package]\nname = "app_c"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "../base" }\n')
    write_file(os.path.join(ws, "app_c", "main.pion"),
               'import "base"\nfn main(w : World) -> Unit {\n  io_println(w, base::base_v(1).to_string())\n}\n')
    if embed:
        with open(os.path.join(ws, "mid", "lib.pion"), "a", encoding="utf-8") as f:
            f.write('\nlet VERSION : String = pkg_version()\npub fn version() -> String { VERSION }\n')
    cas = os.path.join(TMP, "cas" + label)
    bdir = os.path.join(TMP, "barrier" + label)
    os.makedirs(cas, exist_ok=True)
    os.makedirs(bdir, exist_ok=True)
    for fp in ("ready.fifo", "release.fifo"):
        os.mkfifo(os.path.join(bdir, fp))
    subprocess.run(
        [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", os.path.join(TMP, "c" + label + SF_EXT), os.path.join(ws, "app_c")],
        env=dict(os.environ, PION_CACHE_DIR=cas), check=True, capture_output=True, timeout=60,
    )
    env2 = dict(os.environ, PION_CACHE_DIR=cas, PION_CAS_TRACE="1",
                PION_TEST_CAS_SF_MISS_PAUSE=bdir, PION_TEST_CAS_SF_MISS_PAUSE_PKG="mid")
    p2 = subprocess.Popen(
        [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", os.path.join(TMP, "b" + label + SF_EXT), os.path.join(ws, "app_b")],
        env=env2, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    try:
        read_fifo_line(os.path.join(bdir, "ready.fifo"), p2)
        r1 = subprocess.run(
            [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", os.path.join(TMP, "a" + label + SF_EXT), os.path.join(ws, "app_a")],
            env=dict(os.environ, PION_CACHE_DIR=cas, PION_CAS_TRACE="1"), capture_output=True, text=True, timeout=60,
        )
        if r1.returncode != 0:
            raise AssertionError(f"P1 ({label}) failed:\n{r1.stderr}")
        if lost_k1:
            # P1 recorded mid's requests (`obj/K0.emb`) but its `K1` artifacts are
            # gone (as if it was killed between the two): P2 must build `K1` itself.
            # mid's `K1`: the key of the stub that exports `version`.
            sigd = os.path.join(cas, "sig")
            k1 = [nm[: -len(".pionstub")] for nm in os.listdir(sigd) if nm.endswith(".pionstub")
                  and "version" in open(os.path.join(sigd, nm), encoding="utf-8", errors="replace").read()][0]
            k1p = k1[:16]
            for b in ("sig", "ssa", "obj"):
                d = os.path.join(cas, b)
                for nm in (os.listdir(d) if os.path.isdir(d) else []):
                    if nm.startswith(k1):
                        os.remove(os.path.join(d, nm))
        wfd = os.open(os.path.join(bdir, "release.fifo"), os.O_WRONLY)
        try:
            os.write(wfd, b"go\n")
        finally:
            os.close(wfd)
        _, err2 = p2.communicate(timeout=60)
    except Exception:
        p2.kill()
        p2.wait()
        raise
    if p2.returncode != 0:
        raise AssertionError(f"P2 ({label}) failed ({p2.returncode}):\n{err2}")
    if f"{CAS_TAG} pkg=mid MISS" not in r1.stderr:
        raise AssertionError(f"expected P1 ({label}) to build mid while P2 was held; stderr1:\n{r1.stderr}")
    if lost_k1:
        if f"{SF_TAG} pkg=mid REDIRECT-AFTER-LOCK key={k1p}" not in err2 or f"{CAS_TAG} pkg=mid MISS key={k1p}" not in err2:
            raise AssertionError(f"expected P2 ({label}) to redirect to K1={k1p} and build it there; stderr2:\n{err2}")
        if not any(nm.startswith(k1) for nm in os.listdir(os.path.join(cas, "sig"))):
            raise AssertionError(f"P2 ({label}) did not publish mid under K1={k1p}")
        check_sf_output(os.path.join(TMP, "b" + label + SF_EXT), "app_b=32")
        print(f"  Test {label} PASS: K0.emb recorded but K1 lost: P2 redirected to K1, built and published it there")
        return
    if embed:
        ok = f"{SF_TAG} pkg=mid REDIRECT-AFTER-LOCK" in err2 and f"{CAS_TAG} pkg=mid HIT" in err2
        want = "re-resolve mid's key from P1's recorded requests (REDIRECT-AFTER-LOCK) and hit it under K1"
    else:
        ok = f"{SF_TAG} pkg=mid HIT-AFTER-LOCK" in err2
        want = "probe again under its lock and hit mid (HIT-AFTER-LOCK)"
    if not ok or f"{CAS_TAG} pkg=mid MISS" in err2:
        raise AssertionError(f"expected P2 ({label}) to {want}, not build it again; stderr2:\n{err2}")
    check_sf_output(os.path.join(TMP, "b" + label + SF_EXT), "app_b=32")
    print(f"  Test {label} PASS: P2 found P1's mid under the lock it took without waiting ({want.split('(')[1].split(')')[0]}), no duplicate mid")


# Test 1e: the publisher is still building. P1 is held right after it recorded
# `mid`'s compile-time builtin requests (`obj/K0.emb`, PION_TEST_CAS_SF_EMB_PAUSE)
# with `mid`'s artifacts not yet built; P2 starts then, resolves `mid` straight to
# `K1` from the record, misses, and must wait on the same (`K0`) lock P1 holds,
# then hit P1's `K1` artifacts (HIT-AFTER-WAIT), never build `mid` a second time.
def overlap_case() -> None:
    label = "1e"
    ws = os.path.join(TMP, "ws" + label)
    build_shared_ws(ws)
    write_file(os.path.join(ws, "app_c", "pion.toml"),
               '[package]\nname = "app_c"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "../base" }\n')
    write_file(os.path.join(ws, "app_c", "main.pion"),
               'import "base"\nfn main(w : World) -> Unit {\n  io_println(w, base::base_v(1).to_string())\n}\n')
    with open(os.path.join(ws, "mid", "lib.pion"), "a", encoding="utf-8") as f:
        f.write('\nlet VERSION : String = pkg_version()\npub fn version() -> String { VERSION }\n')
    cas = os.path.join(TMP, "cas" + label)
    bdir = os.path.join(TMP, "barrier" + label)
    os.makedirs(cas, exist_ok=True)
    os.makedirs(bdir, exist_ok=True)
    for fp in ("ready.fifo", "release.fifo", "wait.fifo"):
        os.mkfifo(os.path.join(bdir, fp))
    subprocess.run(
        [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", os.path.join(TMP, "c" + label + SF_EXT), os.path.join(ws, "app_c")],
        env=dict(os.environ, PION_CACHE_DIR=cas), check=True, capture_output=True, timeout=60,
    )
    p1 = subprocess.Popen(
        [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", os.path.join(TMP, "a" + label + SF_EXT), os.path.join(ws, "app_a")],
        env=dict(os.environ, PION_CACHE_DIR=cas, PION_CAS_TRACE="1", PION_TEST_CAS_SF_EMB_PAUSE=bdir),
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    try:
        read_fifo_line(os.path.join(bdir, "ready.fifo"), p1)
        p2 = subprocess.Popen(
            [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", os.path.join(TMP, "b" + label + SF_EXT), os.path.join(ws, "app_b")],
            env=dict(os.environ, PION_CACHE_DIR=cas, PION_CAS_TRACE="1", PION_TEST_CAS_SF_WAIT_FIFO=os.path.join(bdir, "wait.fifo")),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            read_fifo_line(os.path.join(bdir, "wait.fifo"), p2)
            wfd = os.open(os.path.join(bdir, "release.fifo"), os.O_WRONLY)
            try:
                os.write(wfd, b"go\n")
            finally:
                os.close(wfd)
            _, err1 = p1.communicate(timeout=60)
            _, err2 = p2.communicate(timeout=60)
        except Exception:
            p2.kill()
            p2.wait()
            raise
    except Exception:
        p1.kill()
        p1.wait()
        raise
    if p1.returncode != 0 or p2.returncode != 0:
        raise AssertionError(f"1e: P1 rc={p1.returncode} P2 rc={p2.returncode}\n{err1}\n{err2}")
    if f"{CAS_TAG} pkg=mid MISS" not in err1:
        raise AssertionError(f"1e: expected P1 to build mid; stderr1:\n{err1}")
    if f"{SF_TAG} pkg=mid WAIT" not in err2 or f"{SF_TAG} pkg=mid HIT-AFTER-WAIT" not in err2 or f"{CAS_TAG} pkg=mid MISS" in err2:
        raise AssertionError(f"1e: expected P2 to wait on mid's K0 lock and hit P1's K1 artifacts, not build mid again; stderr2:\n{err2}")
    check_sf_output(os.path.join(TMP, "b" + label + SF_EXT), "app_b=32")
    print("  Test 1e PASS: P2 came in at K1 while P1 was building mid under K0, waited on the K0 lock and hit (HIT-AFTER-WAIT)")


window_case("1b", False)
window_case("1c", True)
window_case("1d", True, lost_k1=True)
overlap_case()


# ---------------------------------------------------------------------------
# Test 2: SIGKILL crash recovery (kernel drops flock immediately, zero hang)
# ---------------------------------------------------------------------------
print("=== Test 2: SIGKILL holder crash recovery ===")
cas2 = os.path.join(TMP, "cas2")
bdir2 = os.path.join(TMP, "barrier2")
os.makedirs(cas2, exist_ok=True)
os.makedirs(bdir2, exist_ok=True)
ready2 = os.path.join(bdir2, "ready.fifo")
release2 = os.path.join(bdir2, "release.fifo")
os.mkfifo(ready2)
os.mkfifo(release2)

out2_kill = os.path.join(TMP, "kill" + SF_EXT)
out2_rec = os.path.join(TMP, "rec" + SF_EXT)
env_kill = dict(os.environ)
env_kill["PION_CACHE_DIR"] = cas2
env_kill["PION_TEST_CAS_SF_BARRIER"] = bdir2
pk = subprocess.Popen(
    [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", out2_kill, os.path.join(ws1, "app_a")],
    env=env_kill,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
_ = read_fifo_line(ready2, pk)
pk.send_signal(signal.SIGKILL)
pk.wait(timeout=15)

env_rec = dict(os.environ)
env_rec["PION_CACHE_DIR"] = cas2
pr = subprocess.run(
    [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", out2_rec, os.path.join(ws1, "app_b")],
    env=env_rec,
    capture_output=True,
    text=True,
    timeout=60,
)
if pr.returncode != 0:
    raise AssertionError(f"recovery build failed ({pr.returncode}): {pr.stderr}")
check_sf_output(out2_rec, "app_b=32")
print("  Test 2 PASS: SIGKILL released singleflight lock immediately; subsequent build succeeded cleanly")


# ---------------------------------------------------------------------------
# Test 3: 2-core overlap (`ready_miss >= 2 && count_worth_ready >= 1`) +
# worker-scaled ancestor ratio (on >= 8-core hosts, anc ~237 KB / sib ~71 KB
# dispatches both siblings with 0 ancestor fallback under PION_STRICT_PARALLEL=1).
# ---------------------------------------------------------------------------
print("=== Test 3: 2-core overlap & worker-scaled large-ancestor sibling dispatch ===")
ws3 = os.path.join(TMP, "ws3")
write_file(os.path.join(ws3, "anc", "pion.toml"), '[package]\nname = "anc"\nversion = "0.1.0"\n')
anc_lines = ["pub fn id[T](x : T) -> T { x }\n"]
for i in range(1800):
    anc_lines.append(f"pub fn anc_f{i}(x : Int) -> Int {{ let t = x + {i}; t }}\n")
anc_src = "".join(anc_lines)
write_file(os.path.join(ws3, "anc", "lib.pion"), anc_src)

write_file(
    os.path.join(ws3, "s0", "pion.toml"),
    '[package]\nname = "s0"\nversion = "0.1.0"\n\n[dependencies]\nanc = { path = "../anc" }\n',
)
s0_lines = ['import "anc"\n'] + [f"pub fn s0_f{i}(x : Int) -> Int {{ anc::anc_f{i % 100}(x) + {i} }}\n" for i in range(1250)]
s0_src = "".join(s0_lines)
assert len(s0_src) >= 65536 and len(anc_src) <= len(s0_src) * 2
write_file(os.path.join(ws3, "s0", "lib.pion"), s0_src)

write_file(
    os.path.join(ws3, "s1", "pion.toml"),
    '[package]\nname = "s1"\nversion = "0.1.0"\n\n[dependencies]\nanc = { path = "../anc" }\n',
)
write_file(
    os.path.join(ws3, "s1", "lib.pion"),
    'import "anc"\npub fn s1_f7(x : Int) -> Int { anc::anc_f7(x) + 7 }\n',
)

write_file(
    os.path.join(ws3, "app", "pion.toml"),
    '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\ns0 = { path = "../s0" }\ns1 = { path = "../s1" }\n',
)
write_file(
    os.path.join(ws3, "app", "main.pion"),
    'import "s0"\nimport "s1"\nfn main(w : World) -> Unit {\n  io_println(w, (s0::s0_f5(1) + s1::s1_f7(2)).to_string())\n}\n',
)

for j in (1, 2):
    e = dict(os.environ)
    e["PION_CACHE_DIR"] = os.path.join(TMP, f"cas3_j{j}")
    m3_path = os.path.join(TMP, f"ws3_j{j}_metrics.jsonl")
    if j == 2:
        e["PION_SCALE_METRICS_OUT"] = m3_path
        e["PION_STRICT_PARALLEL"] = "1"
    out_bin = os.path.join(TMP, f"ws3_j{j}.bin")
    p = subprocess.run(
        [PIONC, "build", "--release", "--jobs", str(j), "-o", out_bin, os.path.join(ws3, "app")],
        env=e,
        capture_output=True,
        text=True,
        timeout=90,
    )
    if p.returncode != 0:
        raise AssertionError(f"ws3 jobs={j} failed: {p.stderr}")
    assert subprocess.check_output([out_bin], text=True).strip() == "27"
    if j == 2:
        rows = [json.loads(ln) for ln in open(m3_path, encoding="utf-8") if ln.strip()]
        dag_rows = [r for r in rows if r.get("phase") == "ws_dag"]
        assert dag_rows, f"expected ws_dag metrics row, got {rows}"
        r = dag_rows[0]
        print(
            f"  [ws3:j2-overlap] anc={len(anc_src)}B s0={len(s0_src)}B "
            f"dispatched={r['dag_worker_dispatched']} anc_fallback={r['dag_parent_anc_fallback']} "
            f"fallback={r['serial_fallback_reason']}"
        )
        if r["dag_parent_anc_fallback"] != 0:
            raise AssertionError(f"large sibling regressed to ancestor serial fallback: {r}")
        if r["dag_worker_dispatched"] < 1:
            raise AssertionError(f"expected >= 1 worker dispatch for 2-core overlap, got {r}")
        if r["serial_fallback_reason"] != "none":
            raise AssertionError(f"unexpected serial fallback reason: {r}")

if (os.cpu_count() or 1) >= 8:
    ws3b = os.path.join(TMP, "ws3b")
    write_file(os.path.join(ws3b, "anc", "pion.toml"), '[package]\nname = "anc"\nversion = "0.1.0"\n')
    anc3b = "pub fn id[T](x : T) -> T { x }\n" + "".join(
        f"pub fn anc_f{i}(x : Int) -> Int {{ let t = x + {i}; t }}\n" for i in range(4200)
    )
    write_file(os.path.join(ws3b, "anc", "lib.pion"), anc3b)
    for s in ("s0", "s1"):
        write_file(
            os.path.join(ws3b, s, "pion.toml"),
            f'[package]\nname = "{s}"\nversion = "0.1.0"\n\n[dependencies]\nanc = {{ path = "../anc" }}\n',
        )
        ssrc = 'import "anc"\n' + "".join(
            f"pub fn {s}_f{i}(x : Int) -> Int {{ anc::anc_f{i % 100}(x) + {i} }}\n" for i in range(1250)
        )
        assert len(ssrc) >= 65536 and len(anc3b) > len(ssrc) * 2 and len(anc3b) < len(ssrc) * 4
        write_file(os.path.join(ws3b, s, "lib.pion"), ssrc)
    write_file(
        os.path.join(ws3b, "app", "pion.toml"),
        '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\ns0 = { path = "../s0" }\ns1 = { path = "../s1" }\n',
    )
    write_file(
        os.path.join(ws3b, "app", "main.pion"),
        'import "s0"\nimport "s1"\nfn main(w : World) -> Unit {\n  io_println(w, (s0::s0_f5(1) + s1::s1_f7(2)).to_string())\n}\n',
    )
    m3b = os.path.join(TMP, "ws3b_j8_metrics.jsonl")
    e3b = dict(os.environ, PION_CACHE_DIR=os.path.join(TMP, "cas3b_j8"), PION_SCALE_METRICS_OUT=m3b, PION_STRICT_PARALLEL="1")
    out3b = os.path.join(TMP, "ws3b_j8.bin")
    p3b = subprocess.run([PIONC, "build", "--release", "--jobs", "8", "-o", out3b, os.path.join(ws3b, "app")], env=e3b, capture_output=True, text=True, timeout=90)
    if p3b.returncode != 0:
        raise AssertionError(f"ws3b jobs=8 failed: {p3b.stderr}")
    assert subprocess.check_output([out3b], text=True).strip() == "27"
    r3b = [json.loads(ln) for ln in open(m3b, encoding="utf-8") if ln.strip() and '"ws_dag"' in ln][0]
    print(f"  [ws3b:j8-scaled] anc={len(anc3b)}B sib={len(ssrc)}B dispatched={r3b['dag_worker_dispatched']} anc_fallback={r3b['dag_parent_anc_fallback']}")
    assert r3b["dag_worker_dispatched"] >= 2 and r3b["dag_parent_anc_fallback"] == 0, r3b
print("  Test 3 PASS: 2-core overlap & worker-scaled large-ancestor sibling dispatch verified")


# ---------------------------------------------------------------------------
# Test 4: Zero false sharing + immediate per-package release (FIFO, zero sleep)
# P1 builds `base -> slow_pkg -> slow_app` and pauses at a barrier on `slow_pkg`
# AFTER `base` has finished and published. While P1 is frozen:
#   4a) Unrelated 2-package project P2a sharing the same CAS builds with 0 waits.
#   4b) `app_b` (depending ONLY on `base`) finishes BEFORE P1 is released with
#       `base HIT` and `sf_waits == 0`, proving `base`'s lock was released as
#       soon as `base`'s primary artifact published.
# ---------------------------------------------------------------------------
print("=== Test 4: Zero false sharing & per-package lock release while P1 is mid-build ===")
ws4 = os.path.join(TMP, "ws4")
write_file(os.path.join(ws4, "base", "pion.toml"), '[package]\nname = "base"\nversion = "0.1.0"\n')
write_file(os.path.join(ws4, "base", "lib.pion"), "pub fn base_v(x : Int) -> Int { x + 10 }\n")
write_file(
    os.path.join(ws4, "slow_pkg", "pion.toml"),
    '[package]\nname = "slow_pkg"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "../base" }\n',
)
write_file(
    os.path.join(ws4, "slow_pkg", "lib.pion"),
    'import "base"\npub fn slow_v(x : Int) -> Int { base::base_v(x) + 100 }\n',
)
write_file(
    os.path.join(ws4, "slow_app", "pion.toml"),
    '[package]\nname = "slow_app"\nversion = "0.1.0"\n\n[dependencies]\nslow_pkg = { path = "../slow_pkg" }\n',
)
write_file(
    os.path.join(ws4, "slow_app", "main.pion"),
    'import "slow_pkg"\nfn main(w : World) -> Unit { io_println(w, "slow=" + slow_pkg::slow_v(5).to_string()) }\n',
)
write_file(
    os.path.join(ws4, "app_b", "pion.toml"),
    '[package]\nname = "app_b"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "../base" }\n',
)
write_file(
    os.path.join(ws4, "app_b", "main.pion"),
    'import "base"\nfn main(w : World) -> Unit { io_println(w, "app_b=" + (base::base_v(5) + 2).to_string()) }\n',
)
write_file(os.path.join(ws4, "unrel_lib", "pion.toml"), '[package]\nname = "unrel_lib"\nversion = "0.1.0"\n')
write_file(os.path.join(ws4, "unrel_lib", "lib.pion"), "pub fn uval(x : Int) -> Int { x * 3 }\n")
write_file(
    os.path.join(ws4, "unrel_app", "pion.toml"),
    '[package]\nname = "unrel_app"\nversion = "0.1.0"\n\n[dependencies]\nunrel_lib = { path = "../unrel_lib" }\n',
)
write_file(
    os.path.join(ws4, "unrel_app", "main.pion"),
    'import "unrel_lib"\nfn main(w : World) -> Unit { io_println(w, "unrel=" + unrel_lib::uval(9).to_string()) }\n',
)

cas4 = os.path.join(TMP, "cas4")
bdir4 = os.path.join(TMP, "barrier4")
os.makedirs(cas4, exist_ok=True)
os.makedirs(bdir4, exist_ok=True)
ready4 = os.path.join(bdir4, "ready.fifo")
release4 = os.path.join(bdir4, "release.fifo")
os.mkfifo(ready4)
os.mkfifo(release4)

out4_slow = os.path.join(TMP, "slow_app" + SF_EXT)
out4_unrel = os.path.join(TMP, "unrel" + SF_EXT)
out4_b = os.path.join(TMP, "app_b4" + SF_EXT)
env4_p1 = dict(os.environ)
env4_p1["PION_CACHE_DIR"] = cas4
env4_p1["PION_TEST_CAS_SF_BARRIER"] = bdir4
env4_p1["PION_TEST_CAS_SF_BARRIER_PKG"] = "slow_pkg"
p4_1 = subprocess.Popen(
    [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", out4_slow, os.path.join(ws4, "slow_app")],
    env=env4_p1,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
try:
    p4_pid = read_fifo_line(ready4, p4_1)
    print(f"  P1 published base and paused at slow_pkg barrier (pid={p4_pid})")

    m4a = os.path.join(TMP, "m4a.jsonl")
    env4_a = dict(os.environ)
    env4_a["PION_CACHE_DIR"] = cas4
    env4_a["PION_SCALE_METRICS_OUT"] = m4a
    pa = subprocess.run(
        [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", out4_unrel, os.path.join(ws4, "unrel_app")],
        env=env4_a,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if pa.returncode != 0:
        raise AssertionError(f"P2a unrelated build failed ({pa.returncode}): {pa.stderr}")
    check_sf_output(out4_unrel, "unrel=27")
    rows_a = [json.loads(ln) for ln in open(m4a, encoding="utf-8") if ln.strip() and '"ws_dag"' in ln]
    assert rows_a and rows_a[0]["sf_waits"] == 0, f"unrelated project unexpectedly waited: {rows_a}"

    m4b = os.path.join(TMP, "m4b.jsonl")
    env4_b = dict(os.environ)
    env4_b["PION_CACHE_DIR"] = cas4
    env4_b["PION_CAS_TRACE"] = "1"
    env4_b["PION_SCALE_METRICS_OUT"] = m4b
    pb = subprocess.run(
        [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", out4_b, os.path.join(ws4, "app_b")],
        env=env4_b,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if pb.returncode != 0:
        raise AssertionError(f"P2b base-only build failed ({pb.returncode}): {pb.stderr}")
    check_sf_output(out4_b, "app_b=17")
    if f"{CAS_TAG} pkg=base HIT" not in pb.stderr:
        raise AssertionError(f"expected P2b to HIT already-published base while P1 paused; stderr:\n{pb.stderr}")
    rows_b = [json.loads(ln) for ln in open(m4b, encoding="utf-8") if ln.strip() and '"ws_dag"' in ln]
    assert rows_b and rows_b[0]["sf_waits"] == 0, f"base-only peer unexpectedly waited while P1 held slow_pkg: {rows_b}"
    print("  Test 4 PASS: unrelated P2a (sf_waits=0) & base-only P2b (HIT, sf_waits=0) both finished while P1 paused on slow_pkg")

    wfd4 = os.open(release4, os.O_WRONLY)
    try:
        os.write(wfd4, b"go\n")
    except BrokenPipeError:
        pass
    finally:
        os.close(wfd4)
    out4_1, err4_1 = p4_1.communicate(timeout=60)
    if p4_1.returncode != 0:
        raise AssertionError(f"P1 failed after release ({p4_1.returncode}): {err4_1}")
    check_sf_output(out4_slow, "slow=115")
except Exception:
    p4_1.kill()
    p4_1.wait()
    raise


# ---------------------------------------------------------------------------
# Test 5: Deferred-`.o` paths (`--jobs 1` & `PION_NO_DIRECT_OBJ=1`) bypass
# singleflight (zero HOL blocking) + stale `>1h` unindexed `inflight/` lock sweep.
# ---------------------------------------------------------------------------
print("=== Test 5: Deferred-.o singleflight bypass (zero HOL) & stale inflight lock sweep ===")
bdir5 = os.path.join(TMP, "barrier5_unopened")
os.makedirs(bdir5, exist_ok=True)
os.mkfifo(os.path.join(bdir5, "ready.fifo"))
os.mkfifo(os.path.join(bdir5, "release.fifo"))

for label, jobs, extra_env in (
    ("jobs1", "1", {}),
    ("no_direct_obj", "2", {"PION_NO_DIRECT_OBJ": "1"}),
):
    cas5 = os.path.join(TMP, f"cas5_{label}")
    os.makedirs(cas5, exist_ok=True)
    m5 = os.path.join(TMP, f"m5_{label}.jsonl")
    e5 = dict(os.environ)
    e5.update(extra_env)
    e5["PION_CACHE_DIR"] = cas5
    e5["PION_SCALE_METRICS_OUT"] = m5
    # Point barrier at an unopened FIFO: if deferred-`.o` ever acquired a singleflight
    # lock, this process would hang until timeout instead of completing immediately.
    e5["PION_TEST_CAS_SF_BARRIER"] = bdir5
    out5 = os.path.join(TMP, f"slow5_{label}.bin")
    p5 = subprocess.run(
        [PIONC, "build", "--release", "--jobs", jobs, "-o", out5, os.path.join(ws4, "slow_app")],
        env=e5,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if p5.returncode != 0:
        raise AssertionError(f"Test 5 ({label}) failed ({p5.returncode}): {p5.stderr}")
    assert subprocess.check_output([out5], text=True).strip() == "slow=115"
    inflight5 = os.path.join(cas5, "inflight")
    sf_locks5 = [f for f in os.listdir(inflight5) if f.startswith("sf_") and f.endswith(".lock")] if os.path.isdir(inflight5) else []
    assert not sf_locks5, f"Test 5 ({label}): deferred-.o path unexpectedly created sf locks: {sf_locks5}"
    rows5 = [json.loads(ln) for ln in open(m5, encoding="utf-8") if ln.strip() and '"ws_dag"' in ln]
    assert rows5 and rows5[0]["sf_waits"] == 0, f"Test 5 ({label}): unexpected sf_waits: {rows5}"

# 5b: Directory-based stale >1h unindexed inflight lock sweep (and protections)
inflight1 = os.path.join(cas1, "inflight")
indexed_locks = sorted(f for f in os.listdir(inflight1) if f.startswith("sf_") and f.endswith(".lock"))
assert indexed_locks, f"expected Test 1 to create inflight locks in {inflight1}"
keep_indexed = os.path.join(inflight1, indexed_locks[0])
stale_unindexed = os.path.join(inflight1, "sf_00000000000000000000000000000000000000000000000000000000deadbeef.lock")
fresh_unindexed = os.path.join(inflight1, "sf_00000000000000000000000000000000000000000000000000000000cafebabe.lock")
held_unindexed = os.path.join(inflight1, "sf_00000000000000000000000000000000000000000000000000000000feedface.lock")
for p in (stale_unindexed, fresh_unindexed, held_unindexed):
    open(p, "w", encoding="utf-8").close()

old_ts = time.time() - 7200.0
os.utime(keep_indexed, (old_ts, old_ts))
os.utime(stale_unindexed, (old_ts, old_ts))
os.utime(held_unindexed, (old_ts, old_ts))
stamp1 = os.path.join(inflight1, ".last_sweep")
if os.path.exists(stamp1):
    os.remove(stamp1)

held_fd = os.open(held_unindexed, os.O_RDWR)
try:
    fcntl.flock(held_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    e_sw = dict(os.environ)
    e_sw["PION_CACHE_DIR"] = cas1
    out_sw = os.path.join(TMP, "sweep_check" + SF_EXT)
    psw = subprocess.run(
        [PIONC, "build", "--release", "--jobs", "2", *SF_TARGET_ARGS, "-o", out_sw, os.path.join(ws1, "app_a")],
        env=e_sw,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if psw.returncode != 0:
        raise AssertionError(f"sweep trigger build failed ({psw.returncode}): {psw.stderr}")
    assert not os.path.exists(stale_unindexed), "stale >1h unindexed lock file was NOT swept"
    assert os.path.exists(fresh_unindexed), "fresh <1h unindexed lock file was prematurely removed"
    assert os.path.exists(keep_indexed), "indexed key's lock file was wrongly removed"
    assert os.path.exists(held_unindexed), "actively flock-held stale lock file was wrongly removed"
finally:
    fcntl.flock(held_fd, fcntl.LOCK_UN)
    os.close(held_fd)

print("  Test 5 PASS: --jobs 1 & PION_NO_DIRECT_OBJ=1 bypassed singleflight (0 locks/0 waits); stale >1h unindexed inflight sweep verified")

# Test 6: P1 (!pipe big-package chunked compile respects PION_PROC_SLOTS=1 across
# single-pkg, --no-run, and PION_NO_DIRECT_OBJ=1) + P2-2 (cache prune maps
# inflight/sf_tb_<file>.lock -> testbin:<file>). Zero sleep: the QBE shim
# checks that slots/s0.lock exists and is actively flock-held (EWOULDBLOCK).
print("=== Test 6: !pipe big-package PION_PROC_SLOTS=1 enforcement & sf_tb_ prune mapping ===")
real_qbe = os.environ.get("PION_QBE") or os.path.join(os.path.dirname(os.path.abspath(PIONC)), "qbe")
if not os.path.isfile(real_qbe):
    raise AssertionError(f"Test 6: could not locate real qbe binary at {real_qbe}")
qbe_shim = os.path.join(TMP, "qbe_slot_shim.py")
write_file(
    qbe_shim,
    "#!/usr/bin/env python3\n"
    "import errno, fcntl, os, sys\n"
    "cas = os.environ['PION_CACHE_DIR']\n"
    "log_p = os.environ['PION_TEST_QBE_LOG']\n"
    "active_p = os.environ['PION_TEST_QBE_ACTIVE']\n"
    "real = os.environ['PION_TEST_REAL_QBE']\n"
    "s0 = os.path.join(cas, 'slots', 's0.lock')\n"
    "if not os.path.isfile(s0):\n"
    "    sys.stderr.write(f'FAIL: missing slot lock {s0}\\n')\n"
    "    sys.exit(97)\n"
    "fd = os.open(s0, os.O_RDWR)\n"
    "try:\n"
    "    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
    "except OSError as e:\n"
    "    if e.errno not in (errno.EWOULDBLOCK, errno.EAGAIN):\n"
    "        raise\n"
    "else:\n"
    "    fcntl.flock(fd, fcntl.LOCK_UN)\n"
    "    os.close(fd)\n"
    "    sys.stderr.write(f'FAIL: slot lock {s0} was NOT held during qbe\\n')\n"
    "    sys.exit(98)\n"
    "os.close(fd)\n"
    "afd = os.open(active_p, os.O_RDWR | os.O_CREAT, 0o600)\n"
    "try:\n"
    "    fcntl.flock(afd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
    "except OSError as e:\n"
    "    if e.errno in (errno.EWOULDBLOCK, errno.EAGAIN):\n"
    "        sys.stderr.write('FAIL: overlapping qbe execution under PION_PROC_SLOTS=1\\n')\n"
    "        sys.exit(99)\n"
    "    raise\n"
    "os.set_inheritable(afd, True)\n"
    "lfd = os.open(log_p, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)\n"
    "os.write(lfd, f'{os.getpid()}\\n'.encode())\n"
    "os.close(lfd)\n"
    "os.execv(real, [real] + sys.argv[1:])\n",
)
os.chmod(qbe_shim, 0o755)

big_pkg = os.path.join(TMP, "big_slot_pkg")
write_file(big_pkg + "/pion.toml", '[package]\nname = "big_slot"\nversion = "0.1.0"\n')
fn_parts = []
# Generate >4 MiB test SSA so drv_chunk_min_bytes() splits into >=2 chunks (!pipe single-pkg).
for fi in range(800):
    stmts = "".join(
        f"  acc = acc + (if (x + {j}) % 3 == 0 {{ x * {j + 2} }} else {{ {fi * 31 + j} }})\n"
        for j in range(18)
    )
    fn_parts.append(
        f"pub fn f{fi}(x : Int) -> Int {{\n  let mut acc = x + {fi}\n{stmts}  acc\n}}\n"
    )
calls = " + ".join(f"f{fi}(1)" for fi in range(800))
write_file(big_pkg + "/src/lib.pion", "\n".join(fn_parts))
write_file(
    big_pkg + "/src/big_slot_test.pion",
    f'test "big_slot_ok" {{\n  debug_assert(({calls}) != 0, "nonzero")\n}}\n',
)

tb_keep_name = None
cas6_keep = None
modes6 = [
    ("single", [], {}),
    ("no_run", ["--no-run"], {}),
    ("no_direct_obj", [], {"PION_NO_DIRECT_OBJ": "1"}),
]
for mlabel, margs, menv in modes6:
    cas6 = os.path.join(TMP, f"cas6_{mlabel}")
    os.makedirs(cas6, exist_ok=True)
    log6 = os.path.join(TMP, f"qbe6_{mlabel}.log")
    e6 = dict(os.environ)
    e6["PION_CACHE_DIR"] = cas6
    e6["PION_PROC_SLOTS"] = "1"
    e6["PION_QBE"] = qbe_shim
    e6["PION_TEST_REAL_QBE"] = real_qbe
    e6["PION_TEST_QBE_LOG"] = log6
    e6["PION_TEST_QBE_ACTIVE"] = os.path.join(TMP, f"qbe6_{mlabel}.active.lock")
    e6.update(menv)
    p6 = subprocess.run(
        [PIONC, "test", "--jobs", "4", *margs, big_pkg],
        env=e6,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if p6.returncode != 0:
        raise AssertionError(f"Test 6 ({mlabel}) failed ({p6.returncode}):\nstdout={p6.stdout}\nstderr={p6.stderr}")
    calls6 = [ln for ln in open(log6, encoding="utf-8") if ln.strip()]
    assert len(calls6) >= 2, f"Test 6 ({mlabel}): expected >=2 chunked qbe calls, got {len(calls6)}"
    print(f"  Test 6a ({mlabel}) PASS: {len(calls6)} qbe call(s), all held slots/s0.lock")
    if mlabel == "single":
        cas6_keep = cas6
        idx6 = open(os.path.join(cas6, "index.tsv"), encoding="utf-8").read().splitlines()
        for ln in idx6:
            k = ln.split("\t", 1)[0]
            if k.startswith("testbin:") and not k.endswith(".o") and not k.endswith(".reach") and not k.endswith(".wasm"):
                tb_keep_name = k[len("testbin:"):]
                break

assert tb_keep_name and cas6_keep, "Test 6b: failed to find indexed testbin key in index.tsv"
inf6 = os.path.join(cas6_keep, "inflight")
os.makedirs(inf6, exist_ok=True)
tb_indexed_lock = os.path.join(inf6, f"sf_tb_{tb_keep_name}.lock")
tb_stale_lock = os.path.join(inf6, "sf_tb_00000000000000000000000000000000000000000000000000000000deadbeef.lock")
for lp in (tb_indexed_lock, tb_stale_lock):
    open(lp, "w", encoding="utf-8").close()
    old6 = time.time() - 7500.0
    os.utime(lp, (old6, old6))
stamp6 = os.path.join(inf6, ".last_sweep")
if os.path.exists(stamp6):
    os.remove(stamp6)
e6p = dict(os.environ)
e6p["PION_CACHE_DIR"] = cas6_keep
p6p = subprocess.run([PIONC, "cache", "prune", "--json"], env=e6p, capture_output=True, text=True, timeout=30)
if p6p.returncode != 0:
    raise AssertionError(f"Test 6b cache prune failed ({p6p.returncode}): {p6p.stderr}")
assert os.path.exists(tb_indexed_lock), f"Test 6b: indexed lock {tb_indexed_lock} was wrongly pruned"
assert not os.path.exists(tb_stale_lock), f"Test 6b: unindexed stale lock {tb_stale_lock} was NOT pruned"
print("  Test 6b PASS: cache prune kept indexed sf_tb_<file>.lock and swept unindexed sf_tb_ lock")

# Test 6c: P2-1 (drv_test_bin_ready branch promotes staged testmeta under lk
# before an earlier-exit --no-run --json failure in another package skips :5244).
ws6c = os.path.join(TMP, "ws6c")
cas6c = os.path.join(TMP, "cas6c")
os.makedirs(cas6c, exist_ok=True)
write_file(
    ws6c + "/pion.toml",
    '[workspace]\nmembers = ["aaa_ok", "zzz_fail"]\n',
)
write_file(ws6c + "/aaa_ok/pion.toml", '[package]\nname = "aaa_ok"\nversion = "0.1.0"\n')
write_file(
    ws6c + "/aaa_ok/src/ok_test.pion",
    'test "ok" { debug_assert(1 + 1 == 2, "ok") }\n',
)
write_file(ws6c + "/zzz_fail/pion.toml", '[package]\nname = "zzz_fail"\nversion = "0.1.0"\n')
write_file(
    ws6c + "/zzz_fail/src/fail_test.pion",
    'extern "C" fn pion_missing_sym_for_test6c() -> Int = "pion_missing_sym_for_test6c"\n'
    'test "fail_link" { debug_assert(unsafe { pion_missing_sym_for_test6c() } == 0, "fail") }\n',
)
e6c = dict(os.environ)
e6c["PION_CACHE_DIR"] = cas6c
p6c_pre = subprocess.run(
    [PIONC, "test", "--jobs", "1", "--no-run", ws6c + "/aaa_ok"],
    env=e6c,
    capture_output=True,
    text=True,
    timeout=30,
)
if p6c_pre.returncode != 0:
    raise AssertionError(f"Test 6c prebuild failed ({p6c_pre.returncode}): {p6c_pre.stderr}")
tm_dir6c = os.path.join(cas6c, "testmeta")
tm_files6c = sorted(f for f in os.listdir(tm_dir6c) if f.endswith(".tsv"))
assert len(tm_files6c) == 1, f"Test 6c: expected 1 testmeta file, got {tm_files6c}"
tm_path6c = os.path.join(tm_dir6c, tm_files6c[0])
os.remove(tm_path6c)
p6c = subprocess.run(
    [PIONC, "test", "--jobs", "1", "--no-run", "--json", ws6c],
    env=e6c,
    capture_output=True,
    text=True,
    timeout=30,
)
assert p6c.returncode != 0, f"Test 6c: expected zzz_fail link error, got rc=0 stdout={p6c.stdout}"
assert os.path.isfile(tm_path6c), f"Test 6c: testmeta {tm_path6c} was NOT promoted on drv_test_bin_ready before --no-run --json error exit"
print("  Test 6c PASS: drv_test_bin_ready promoted testmeta before sibling --no-run --json failure exit")
print("[SUMMARY] cas_singleflight: 6/6 PASS (per-key singleflight HIT-AFTER-WAIT, SIGKILL recovery, large-ancestor sibling parallel, zero false sharing & per-package release, deferred-.o bypass & stale lock sweep, !pipe slot budget + mutual exclusion + sf_tb_ prune + ready testmeta promotion)")
PYEOF
