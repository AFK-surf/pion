"""Windows x64 MSVC cstub, native binary CAS and std C glue checks."""

from concurrent.futures import ThreadPoolExecutor, as_completed
import datetime
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import threading
import time


TIMER_LOCK = threading.Lock()
TWO_C_SRC = """\
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
int two(void) { return 20; }
"""


def timer(label, suffix=""):
    now = datetime.datetime.now().strftime("%H:%M:%S.%f")[:-4]
    with TIMER_LOCK:
        print(f"[MSVC_TIMER] {label} {now}{suffix}", flush=True)


def write_fixtures(ws):
    def write(name, source):
        path = ws / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(source.encode("utf-8"))

    write("msvc_host/compat/compat_hdr.h", """\
#define COMPAT_BASE 100
""")
    write("msvc_host/native/native_hdr.h", """\
#define NATIVE_BASE 200
""")
    write("msvc_host/compat/c1.c", """\
#include <stdint.h>
#include "pion_rt.h"
#include "compat_hdr.h"
int32_t msvc_c1(void) { return COMPAT_BASE + 1; }
""")
    write("msvc_host/native/m1.cpp", """\
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <d3d11.h>
#include <vector>
#include <cstdint>
#include "compat_hdr.h"
#include "native_hdr.h"
extern "C" int32_t msvc_p1(void) {
  D3D11_VIEWPORT vp = {};
  vp.Width = (float)(NATIVE_BASE + 10);
  std::vector<int32_t> v;
  v.push_back((int32_t)vp.Width);
  v.push_back(GetCurrentProcessId() != 0 ? 1 : 0);
  return v[0] + v[1];
}
""")
    write("msvc_host/native/m2.cpp", """\
#include <vector>
#include <cstdint>
#include "native_hdr.h"
extern "C" int32_t msvc_p2(void) {
  std::vector<int32_t> v;
  v.push_back(NATIVE_BASE);
  v.push_back(20);
  v.push_back(2);
  return v[0] + v[1] + v[2];
}
""")
    write("msvc_host/native/m3.c", """\
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include "compat_hdr.h"
#include "native_hdr.h"
int32_t msvc_c3(void) {
  return COMPAT_BASE + NATIVE_BASE + (GetCurrentProcessId() != 0 ? 3 : 0);
}
""")
    write("msvc_host/pion.toml", """\
[package]
name = "msvc_host"
version = "0.1.0"

[link.windows]
c_sources = ["compat/c1.c", "native/m1.cpp", "native/m2.cpp", "native/m3.c"]
cc_flags = ["-O2", "-Icompat", "-Inative", "-D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH"]
""")
    write("msvc_host/src/lib.pion", """\
extern "C" fn msvc_c1() -> Int = "msvc_c1"
extern "C" fn msvc_p1() -> Int = "msvc_p1"
extern "C" fn msvc_p2() -> Int = "msvc_p2"
extern "C" fn msvc_c3() -> Int = "msvc_c3"

pub fn host_sum() -> Int {
  unsafe { msvc_c1() + msvc_p1() + msvc_p2() + msvc_c3() }
}
""")
    write("msvc_app/app_c.c", """\
#include <stdint.h>
int32_t msvc_app_c(void) { return 99; }
""")
    write("msvc_app/pion.toml", """\
[package]
name = "msvc_app"
version = "0.1.0"

[dependencies]
msvc_host = { path = "../msvc_host" }

[link]
c_sources = ["app_c.c"]
cc_flags = ["-O2"]
""")
    write("msvc_app/src/main.pion", """\
import "msvc_host"

extern "C" fn msvc_app_c() -> Int = "msvc_app_c"

pub fn msvc_total() -> Int {
  msvc_host::host_sum() + unsafe { msvc_app_c() }
}

pub fn main(w : World) -> Int {
  io_println(w, "msvc_cstub=" + msvc_total().to_string())
  0
}
""")
    # No cc_flags: --release must supply the default optimization level.
    # Also exercise pion_rt_budget_counters from the single-object MSVC runtime
    # build (`-DPION_RT_WITH_MATH -DPION_RT_WITH_BUDGET_STUB`) without PION_RT_LIB,
    # and `--wrap` with lld-link: main's call goes through `__wrap_msvc_plain_c`.
    write("msvc_plain/plain_c.c", """\
#include <stdint.h>
extern int32_t pion_rt_budget_counters(int64_t *out, int32_t count);
int32_t msvc_plain_c(void) {
  int64_t buf[8];
  for (int i = 0; i < 8; i++) buf[i] = 100 + i;
  if (pion_rt_budget_counters(0, 8) != 0) return -1;
  if (pion_rt_budget_counters(buf, 0) != 0) return -2;
  if (pion_rt_budget_counters(buf, -1) != 0) return -3;
  for (int i = 0; i < 8; i++) {
    if (buf[i] != 100 + i) return -4;
  }
  if (pion_rt_budget_counters(buf, 3) != 0) return -5;
  for (int i = 0; i < 3; i++) {
    if (buf[i] != 0) return -6;
  }
  for (int i = 3; i < 8; i++) {
    if (buf[i] != 100 + i) return -7;
  }
  if (pion_rt_budget_counters(buf, 8) != 0) return -8;
  for (int i = 0; i < 8; i++) {
    if (buf[i] != 0) return -9;
  }
  return 99;
}
extern int32_t __real_msvc_plain_c(void);
int32_t __wrap_msvc_plain_c(void) { return 900 + __real_msvc_plain_c(); }
""")
    write("msvc_plain/pion.toml", """\
[package]
name = "msvc_plain"
version = "0.1.0"

[link]
c_sources = ["plain_c.c"]
flags = ["-Wl,--wrap=msvc_plain_c"]
""")
    write("msvc_plain/src/main.pion", """\
extern "C" fn msvc_plain_c() -> Int = "msvc_plain_c"

pub fn main(w : World) -> Int {
  io_println(w, "msvc_plain=" + unsafe { msvc_plain_c() }.to_string())
  0
}
""")
    # A Pion type error while its c_source compiles in the overlapped runner.
    write("msvc_err/err_c.c", """\
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
int32_t msvc_err_c(void) { return GetCurrentProcessId() != 0 ? 7 : 0; }
""")
    write("msvc_err/pion.toml", """\
[package]
name = "msvc_err"
version = "0.1.0"

[dependencies]
msvc_host = { path = "../msvc_host" }

[link]
c_sources = ["err_c.c"]
cc_flags = ["-O2"]
""")
    write("msvc_err/src/main.pion", """\
import "msvc_host"

extern "C" fn msvc_err_c() -> Int = "msvc_err_c"

pub fn main(w : World) -> Int {
  let s : String = unsafe { msvc_err_c() } + msvc_host::host_sum()
  io_println(w, s)
  0
}
""")
    write("msvc_app/src/msvc_test.pion", """\
test "msvc_cstub_ok" {
  debug_assert(msvc_total() == 936, "msvc_cstub_ok")
}
""")


def ver_key(name):
    parts = []
    for p in name.split("."):
        try:
            parts.append((0, int(p)))
        except ValueError:
            parts.append((1, p))
    return parts


def discover_msvc_direct(vs_root):
    msvc_base = os.path.join(vs_root, "VC", "Tools", "MSVC")
    if not os.path.isdir(msvc_base):
        return None, f"no_msvc_base:{msvc_base}"
    msvc_vers = sorted(os.listdir(msvc_base), key=ver_key, reverse=True)
    default_txt = os.path.join(vs_root, "VC", "Auxiliary", "Build", "Microsoft.VCToolsVersion.default.txt")
    if os.path.isfile(default_txt):
        try:
            with open(default_txt, "r", encoding="utf-8", errors="ignore") as df:
                def_ver = df.read().strip()
            if def_ver and def_ver in msvc_vers:
                msvc_vers = [def_ver] + [v for v in msvc_vers if v != def_ver]
        except OSError:
            pass
    msvc_dir = None
    for v in msvc_vers:
        cand = os.path.join(msvc_base, v)
        if (os.path.isfile(os.path.join(cand, "include", "vcruntime.h"))
                and os.path.isfile(os.path.join(cand, "lib", "x64", "libcmt.lib"))):
            msvc_dir = cand
            break
    if not msvc_dir:
        return None, f"no_msvc_ver:{msvc_vers[:3]}"
    kits_root = None
    for base in (r"C:\Program Files (x86)\Windows Kits\10", r"C:\Program Files\Windows Kits\10"):
        if os.path.isdir(os.path.join(base, "Include")) and os.path.isdir(os.path.join(base, "Lib")):
            kits_root = base
            break
    if not kits_root:
        return None, "no_windows_kits_10"
    sdk_ver = None
    for v in sorted(os.listdir(os.path.join(kits_root, "Include")), key=ver_key, reverse=True):
        inc_v = os.path.join(kits_root, "Include", v)
        lib_v = os.path.join(kits_root, "Lib", v)
        if (os.path.isfile(os.path.join(inc_v, "ucrt", "stdio.h"))
                and os.path.isfile(os.path.join(inc_v, "um", "d3d11.h"))
                and os.path.isdir(os.path.join(lib_v, "ucrt", "x64"))
                and os.path.isdir(os.path.join(lib_v, "um", "x64"))):
            sdk_ver = v
            break
    if not sdk_ver:
        return None, "no_sdk_ver"
    inc_dirs = [os.path.join(msvc_dir, "include")]
    atlmfc_inc = os.path.join(msvc_dir, "atlmfc", "include")
    if os.path.isdir(atlmfc_inc):
        inc_dirs.append(atlmfc_inc)
    for sub in ("ucrt", "shared", "um", "winrt", "cppwinrt"):
        d = os.path.join(kits_root, "Include", sdk_ver, sub)
        if os.path.isdir(d):
            inc_dirs.append(d)
    lib_dirs = [os.path.join(msvc_dir, "lib", "x64")]
    atlmfc_lib = os.path.join(msvc_dir, "atlmfc", "lib", "x64")
    if os.path.isdir(atlmfc_lib):
        lib_dirs.append(atlmfc_lib)
    lib_dirs.append(os.path.join(kits_root, "Lib", sdk_ver, "ucrt", "x64"))
    lib_dirs.append(os.path.join(kits_root, "Lib", sdk_ver, "um", "x64"))
    msvc_bin = os.path.join(msvc_dir, "bin", "Hostx64", "x64")
    vs_slash = vs_root.rstrip("\\/") + "\\"
    vc_slash = msvc_dir.rstrip("\\/") + "\\"
    kits_slash = kits_root.rstrip("\\/") + "\\"
    sdk_slash = sdk_ver.rstrip("\\/") + "\\"
    return (
        ";".join(inc_dirs),
        ";".join(lib_dirs),
        msvc_bin if os.path.isdir(msvc_bin) else "",
        vs_slash,
        vc_slash,
        kits_slash,
        sdk_slash,
        sdk_ver,
    ), None


def vcvars_env(vcvars):
    # Pass the path through the environment so cmd sees real quotes around it.
    # /u makes the built-in SET write UTF-16LE even when stdout is a pipe.
    command = 'cmd.exe /d /u /c call "%PION_VCVARS%" >nul && set'
    output = subprocess.check_output(command, env=dict(
        os.environ, VSCMD_SKIP_SENDTELEMETRY="1", PION_VCVARS=str(vcvars)))
    env = {}
    for line in output.decode("utf-16le").splitlines():
        key, sep, value = line.partition("=")
        if key and sep:
            env[key.upper()] = value
    if not all(env.get(k) for k in ("PATH", "INCLUDE", "LIB")):
        sys.exit("FAIL: incomplete vcvars64 environment")
    return env


def toolchain():
    vswhere = Path(r"C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe")
    vs = None
    if vswhere.is_file():
        result = subprocess.run([
            vswhere, "-latest", "-products", "*", "-requires",
            "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
            "-property", "installationPath", "-utf8",
        ], stdout=subprocess.PIPE)
        if result.returncode == 0 and result.stdout.strip():
            vs = Path(result.stdout.decode("utf-8-sig").strip())
    vcvars = vs / "VC/Auxiliary/Build/vcvars64.bat" if vs else None
    candidates = [Path(r"C:\Program Files\LLVM\bin")]
    if vs:
        candidates.append(vs / "VC/Tools/Llvm/x64/bin")
    llvm = next((d for d in candidates if (d / "clang.exe").is_file()
                 and (d / "clang++.exe").is_file()), None)
    if not llvm or not vcvars or not vcvars.is_file():
        if any(os.getenv(k) in ("true", "1") for k in ("CI", "GITHUB_ACTIONS")):
            sys.exit("FAIL: Windows CI requires LLVM clang/clang++ and VS vcvars64.bat "
                     f"(llvm_bin={llvm} vcvars={vcvars} vs_path={vs})")
        print("[SKIP] Windows parallel cstub CAS (LLVM clang/clang++ MSVC not installed on this host)")
        return None

    # Reconstruct the standard layout without running the slow vcvars scripts.
    start = time.perf_counter()
    layout, reason = discover_msvc_direct(str(vs))
    ms = (time.perf_counter() - start) * 1000
    if layout and all(not any(c in value for c in '"\r\n') for value in layout):
        inc, lib, tools, vs_dir, vc_dir, kits, sdk_dir, sdk = layout
        timer("env_direct", f" ({ms:.0f}ms)")
        env = dict(os.environ, VSINSTALLDIR=vs_dir, VCTOOLSINSTALLDIR=vc_dir,
                   WINDOWSSDKDIR=kits, WINDOWSSDKVERSION=sdk_dir,
                   UNIVERSALCRTSDKDIR=kits, UCRTVERSION=sdk, INCLUDE=inc, LIB=lib)
        if tools:
            env["PATH"] = tools + ";" + env["PATH"]
        timer("bat_start")
    else:
        timer(f"env_vcvars64({reason})", f" ({ms:.0f}ms)")
        timer("bat_start")
        env = vcvars_env(vcvars)
    timer("after_env")
    return llvm, env


def run_pionc(cmd, env, trace, label, *, cold=False, test_out=None):
    print(f"=== [WIN_CSTUB_PAR MSVC] {label} trace ===", flush=True)
    with trace.open("wb") as log:
        if cold:
            start = time.perf_counter()
            # Only stderr is piped. Drain through EOF, including a final partial
            # line, and keep the watchdog's trace current while pionc runs.
            with subprocess.Popen(cmd, env=env, stderr=subprocess.PIPE) as proc:
                for line in proc.stderr:
                    log.write(line)
                    log.flush()
                    text = line.decode("utf-8", "replace").rstrip("\r\n")
                    print(f"[MSVC_TRACE_T] +{time.perf_counter() - start:.1f}s {text}", flush=True)
            rc = proc.returncode
        elif test_out:
            with test_out.open("wb") as out:
                rc = subprocess.run(cmd, env=env, stdout=out, stderr=log).returncode
        else:
            rc = subprocess.run(cmd, env=env, stderr=log).returncode
    text = trace.read_text(encoding="utf-8", errors="replace")
    print(text, flush=True)
    if rc:
        if test_out:
            print(test_out.read_text(encoding="utf-8", errors="replace"), file=sys.stderr)
        sys.exit(f"FAIL: WIN_CSTUB_PAR MSVC {label} exited with rc={rc}")
    return text


def read_coff_header(path, label):
    with path.open("rb") as f:
        hdr = f.read(20)
    if len(hdr) < 20:
        sys.exit(f"FAIL: {label}: truncated COFF header in {path.name}")
    w0, w1 = struct.unpack_from("<HH", hdr, 0)
    if w0 == 0 and w1 == 0xFFFF:
        ver, mach, ts = struct.unpack_from("<HHI", hdr, 4)
        if ver != 2:
            sys.exit(f"FAIL: {label}: unexpected bigobj version {ver} in {path.name}")
        return mach, ts, True
    return w0, struct.unpack_from("<I", hdr, 4)[0], False


def assert_coff_zero_timestamp(cas_dir, label, out=sys.stdout):
    objs = sorted((cas_dir / "obj").glob("cstub_*.o"))
    if not objs:
        sys.exit(f"FAIL: {label}: no cstub_*.o in {cas_dir / 'obj'}")
    for path in objs:
        mach, ts, _ = read_coff_header(path, label)
        if mach not in (0x8664, 0xAA64, 0x014C):
            sys.exit(f"FAIL: {label}: unexpected COFF machine 0x{mach:x} in {path.name}")
        if ts != 0:
            sys.exit(f"FAIL: {label}: COFF TimeDateStamp=0x{ts:08x} (want 0) in {path.name}")
    print(f"[PASS] {label}: {len(objs)} COFF .obj TimeDateStamp == 0", file=out)


def check_cas(cas, traces):
    for folder, pattern, expected in (("obj", "cstub_*.o", 5), ("bin", "msvc_app_*.exe", 2)):
        print(f"=== [WIN_CSTUB_PAR MSVC] CAS {folder}/ ===")
        files = sorted((cas / folder).iterdir())
        for path in files:
            print(path.stat().st_size, path.name)
        count = sum(p.is_file() and p.match(pattern) for p in files)
        if count != expected:
            sys.exit(f"FAIL: WIN_CSTUB_PAR MSVC expected {expected} {pattern}, got {count}")
    assert_coff_zero_timestamp(cas, "WIN_CSTUB_PAR MSVC clang")

    # The cold build's five misses compiled in the runner beside the package DAG
    # (`drv_ws_cstub_overlap_start`; its job object on Windows), with a result.
    cold = traces["cold build"]
    if "[cas] cstub overlap: 5 compiles on 4 threads" not in cold or "no complete result" in cold:
        sys.exit("FAIL: WIN_CSTUB_PAR MSVC cold build did not overlap its c_sources")
    for label in ("cold build", "warm build", "warm test"):
        text = traces[label]
        if "(local:" in text:
            sys.exit(f"FAIL: WIN_CSTUB_PAR MSVC fell back to local in {label}")
        if label != "cold build":
            hits = len(re.findall(r"\[cas\] cstub=.* HIT ", text))
            if hits != 5 or re.search(r"\[cas\] cstub=.* MISS ", text):
                sys.exit(f"FAIL: WIN_CSTUB_PAR MSVC {label} expected 5 HIT and 0 MISS (got hits={hits})")
    for label, status in (("cold build", "MISS"), ("warm build", "HIT"),
                          ("switched whitelisted LIB build", "MISS")):
        marker = f"[cas] bin=msvc_app {status}"
        if marker not in traces[label]:
            sys.exit(f"FAIL: WIN_CSTUB_PAR MSVC {label} missing '{marker}'")
    for label in ("custom LIB build", "_LINK_ env build"):
        if re.search(r"\[cas\] bin=msvc_app (HIT|MISS)", traces[label]):
            sys.exit(f"FAIL: WIN_CSTUB_PAR MSVC {label} must bypass nativebin CAS!")
    print("[PASS] Windows parallel cstub + nativebin CAS (LLVM clang/clang++ MSVC: cold MISS -> "
          "warm HIT -> warm test HIT + custom LIB/_LINK_ fail-closed + winlib switch MISS)")


def check_builds(tmp, root, pionc, qbe, llvm, msvc):
    # Start checks with no build dependency (std C sources and direct cl.exe
    # /Brepro) alongside build 1; clang-cl and cl.exe driver checks wait only
    # for build 1's atomically published pion_rt_msvc_*.o instead of all of
    # build 1 (cstubs + link).
    ws = tmp / "win_msvc_cstub_ws"
    cas = tmp / "cas_win_msvc_cstub"
    custom = tmp / "custom_win_lib"
    cas.mkdir()
    custom.mkdir()
    write_fixtures(ws)
    app = ws / "msvc_app"
    env = dict(msvc, PATH=f"{llvm};{msvc['PATH']}", CC=str(llvm / "clang.exe"),
               CXX=str(llvm / "clang++.exe"), PION_WIN_ABI="msvc", CPATH=str(root / "runtime"),
               PION_CAS_TRACE="1", PION_CACHE_DIR=str(cas), PION_QBE=str(qbe))
    env.pop("PION_RT_LIB", None)
    env.pop("_LINK_", None)
    cl = shutil.which("cl.exe", path=env["PATH"])
    if not cl or not (llvm / "clang-cl.exe").is_file():
        sys.exit(f"FAIL: WIN_NORUN_CSTUB needs cl.exe and clang-cl.exe (cl={cl})")
    cl_path = Path(cl)
    clang_cl_path = llvm / "clang-cl.exe"

    rt_stop = threading.Event()
    rt_t0 = time.perf_counter()

    def watch_rt():
        found = wait_for_rt_obj(cas / "obj", rt_stop)
        if found is None:
            raise SystemExit(f"FAIL: WIN_NORUN_CSTUB missing pion_rt_msvc_*.o in {cas / 'obj'}")
        timer("rt_obj_ready", f" ({time.perf_counter() - rt_t0:.2f}s)")
        return found

    checks = []
    rt_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="watch_rt_obj")
    primary_exc = None
    try:
        rt_future = rt_pool.submit(watch_rt)
        checks.append(Background(check_csrc, tmp, root, llvm / "clang.exe", env, label="check_csrc"))
        checks.append(Background(check_cl_repro, tmp, cl_path, env, label="check_cl_repro"))
        for cc in (clang_cl_path, cl_path):
            checks.append(Background(
                check_driver, tmp, pionc, cc, rt_future, env,
                label=f"check_driver_{cc.stem.lower()}",
            ))

        lib = env["LIB"]
        probe = r"C:\Program Files\LLVM\lib_winlib_miss_probe"
        cases = [
            ("cold build", "after_build1", {}),
            ("warm build", "after_build2", {}),
            ("custom LIB build", "after_build3_custom_lib", {"LIB": f"{custom};{lib}"}),
            ("_LINK_ env build", "after_build4_link_env", {"_LINK_": "/NOLOGO"}),
            ("switched whitelisted LIB build", "after_build5_winlib_miss", {"LIB": f"{lib};{probe}"}),
        ]
        traces = {}
        outputs = []
        for i, (label, stamp, changes) in enumerate(cases, 1):
            exe = tmp / f"win_msvc_cstub_{i}.exe"
            # Five C/C++ sources: --jobs 4 compiles the cold build's cstubs in one wave.
            t_step = time.perf_counter()
            try:
                traces[label] = run_pionc([pionc, "build", "--jobs", "4", "-o", exe, app],
                                          dict(env, **changes), exe.with_suffix(".trace"), label, cold=i == 1)
            finally:
                if i == 1:
                    rt_stop.set()
            timer(stamp, f" ({time.perf_counter() - t_step:.2f}s)")
            outputs.append((exe, "msvc_cstub=936"))
            if i == 1:
                if rt_future.result() is None:
                    sys.exit(f"FAIL: WIN_NORUN_CSTUB missing pion_rt_msvc_*.o in {cas / 'obj'}")
                t_ab = time.perf_counter()
                check_abort(tmp, ws, cas, pionc, env)
                timer("after_abort", f" ({time.perf_counter() - t_ab:.2f}s)")
            if i == 2:
                t_wt = time.perf_counter()
                traces["warm test"] = run_pionc(
                    [pionc, "test", app], env, tmp / "win_msvc_cstub_test.trace",
                    "warm test", test_out=tmp / "win_msvc_cstub_test.out")
                timer("after_test", f" ({time.perf_counter() - t_wt:.2f}s)")

        # Check the CAS while it holds only msvc_host/msvc_app's entries, then let
        # build 6 share it: its runtime object (key: clang, MSVC environment and
        # runtime sources, not --release) hits build 1's instead of compiling
        # pion_rt.c + pion_math.c + pion_budget_stub.c again, while msvc_plain itself still builds cold.
        check_cas(cas, traces)
        plain = tmp / "win_msvc_plain_rel.exe"
        t_b6 = time.perf_counter()
        run_pionc([pionc, "build", "--release", "-o", plain, ws / "msvc_plain"],
                  env, plain.with_suffix(".trace"), "release default opt")
        timer("after_build6_release_default_opt", f" ({time.perf_counter() - t_b6:.2f}s)")
        outputs.append((plain, "msvc_plain=999"))
        for exe, expected in outputs:
            actual = subprocess.check_output([exe], encoding="utf-8").rstrip("\n")
            if actual != expected:
                sys.exit(f"FAIL: WIN_CSTUB_PAR MSVC {exe.name} expected {expected}, got {actual!r}")
    except BaseException as exc:  # noqa: BLE001 - preserve foreground failure over cleanup errors
        primary_exc = exc
        raise
    finally:
        rt_stop.set()
        try:
            rt_pool.shutdown(wait=True)
        finally:
            bg_errors = [check.join() for check in checks]
        if primary_exc is None:
            for e in bg_errors:
                if e is not None:
                    raise e


def check_abort(tmp, ws, cas, pionc, env):
    """A Pion type error with the overlapped runner started: the type error
    alone is reported, and the runner's job object (the runner and its
    compiler) is killed and drained before the staging directory goes, so no
    file lock keeps it. msvc_host's c_sources hit the cold build's CAS, the
    one miss (err_c.c) runs in the runner."""
    exe = tmp / "win_msvc_err.exe"
    r = subprocess.run([pionc, "build", "--jobs", "4", "-o", exe, ws / "msvc_err"],
                       env=env, capture_output=True)
    out = r.stdout.decode("utf-8", "replace") + r.stderr.decode("utf-8", "replace")
    print("=== [WIN_CSTUB_PAR MSVC] type error abort ===", out, sep="\n", flush=True)
    if r.returncode == 0 or '"code":"E_' not in out:
        sys.exit(f"FAIL: WIN_CSTUB_PAR MSVC type error build: rc={r.returncode}, no Pion diagnostic")
    if not re.search(r"\[cas\] cstub overlap: \d+ compiles on \d+ threads", out):
        sys.exit("FAIL: WIN_CSTUB_PAR MSVC type error build did not overlap its c_source")
    if "failed to compile c_source" in out or exe.exists():
        sys.exit("FAIL: WIN_CSTUB_PAR MSVC type error build reported C output or wrote a binary")
    left = [p.name for p in (cas / "obj").iterdir() if "cstub_stage" in p.name]
    if left:
        sys.exit(f"FAIL: WIN_CSTUB_PAR MSVC staging directory left after the abort: {left}")
    print("[PASS] Windows cstub overlap abort: type error alone, runner job killed, no staging left")


def find_rt_obj(cas_obj):
    try:
        candidates = sorted(cas_obj.glob("pion_rt_msvc_*.o"))
    except OSError:
        return None
    for path in candidates:
        try:
            if path.is_file() and path.stat().st_size > 0:
                return path
        except OSError:
            continue
    return None


def wait_for_rt_obj(cas_obj, stop, poll_s=0.05):
    # pionc compiles pion_rt_msvc_*.o to a sibling .tmp.* path and publishes it
    # atomically via MoveFileExW(src, dst, 0) (same directory, no replace), so
    # once the exact .o name appears it is complete and immutable.
    while True:
        stopping = stop.is_set()
        found = find_rt_obj(cas_obj)
        if found is not None:
            return found
        if stopping:
            return None
        stop.wait(poll_s)


class Background:
    """`check(*args, out=, err=)` on a background thread; its output is buffered
    and printed, and its failure returned, by join()."""

    def __init__(self, check, *args, label=None):
        self.check = check
        self.label = label or check.__name__
        self.out = io.StringIO()
        self.err = io.StringIO()
        self.exit = None
        self.started = time.perf_counter()
        self.finished_at = ""
        self.dur = 0.0
        self.thread = threading.Thread(target=self.run, args=args, name=self.label, daemon=True)
        self.thread.start()

    def run(self, *args):
        try:
            self.check(*args, out=self.out, err=self.err)
        except SystemExit as e:
            self.exit = e
        except BaseException as e:  # noqa: BLE001 - re-raised on the main thread
            self.exit = SystemExit(f"FAIL: {self.label} raised {e!r}")
        finally:
            self.finished_at = datetime.datetime.now().strftime("%H:%M:%S.%f")[:-4]
            self.dur = time.perf_counter() - self.started

    def join(self):
        self.thread.join()
        print(self.out.getvalue(), end="", flush=True)
        print(self.err.getvalue(), end="", file=sys.stderr, flush=True)
        if self.exit is not None:
            print(self.exit, file=sys.stderr, flush=True)
        timer(f"after_{self.label}", f" done={self.finished_at} dur={self.dur:.2f}s")
        return self.exit


def check_cl_repro(tmp, cc, env, out=sys.stdout, err=sys.stderr):
    """Direct cl.exe /Brepro with a fixed /Fo is byte-identical across
    wall-clock seconds. Independent of pionc, rt_obj and build 1."""
    t_start = time.perf_counter()
    repro_dir = tmp / "cl_repro_check"
    repro_dir.mkdir(parents=True, exist_ok=True)
    src = repro_dir / "two.c"
    src.write_bytes(TWO_C_SRC.encode("utf-8"))
    fo = repro_dir / "x.obj"
    cmd = [str(cc), "/nologo", "/O2", "/Gy", "/Gw", "/bigobj", "/Brepro", "/c", str(src), f"/Fo{fo}"]
    lo = int(time.time()) - 60

    def run_cl(tag):
        t0 = time.perf_counter()
        r = subprocess.run(cmd, env=env, capture_output=True)
        dur = time.perf_counter() - t0
        if r.returncode:
            print(r.stdout.decode("utf-8", "replace"), file=err)
            print(r.stderr.decode("utf-8", "replace"), file=err)
            sys.exit(f"FAIL: WIN_NORUN_CSTUB cl /Brepro {tag} exited with rc={r.returncode}")
        return dur

    d1 = run_cl("#1")
    b1 = fo.read_bytes()
    _, ts1, _ = read_coff_header(fo, "WIN_NORUN_CSTUB cl /Brepro #1")
    time.sleep(1.1)
    d2 = run_cl("#2")
    b2 = fo.read_bytes()
    _, ts2, _ = read_coff_header(fo, "WIN_NORUN_CSTUB cl /Brepro #2")
    sha1, sha2 = hashlib.sha256(b1).hexdigest(), hashlib.sha256(b2).hexdigest()
    t_hi = int(time.time()) + 60
    if b1 != b2 or sha1 != sha2 or ts1 != ts2:
        sys.exit(
            f"FAIL: WIN_NORUN_CSTUB cl: /Brepro same-/Fo differed across 1.1s "
            f"(ts 0x{ts1:08x} vs 0x{ts2:08x}, sha256 {sha1[:12]} vs {sha2[:12]})"
        )
    if ts1 != 0 and lo <= ts1 <= t_hi:
        sys.exit(
            f"FAIL: WIN_NORUN_CSTUB cl: /Brepro same-/Fo TimeDateStamp=0x{ts1:08x} inside "
            f"wall-clock window 0x{lo:08x}..0x{t_hi:08x}"
        )
    total = time.perf_counter() - t_start
    print(f"[MSVC_TIMER] cl_repro run1={d1:.2f}s sleep=1.10s run2={d2:.2f}s total={total:.2f}s", file=out)
    print(
        f"[PASS] WIN_NORUN_CSTUB cl: same-/Fo /Brepro byte-identical across 1.1s "
        f"(TimeDateStamp=0x{ts1:08x}, sha256={sha1[:12]})",
        file=out,
    )


def check_driver(tmp, pionc, cc, rt_future, env, out=sys.stdout, err=sys.stderr):
    """`pionc test --no-run` with `cc` (`cl.exe` or `clang-cl`): C objects are
    reused, by `pionc test` too, and compiled again when a header changes or one
    that `__has_include` missed appears. `--wrap` works with clang-cl's lld-link;
    `cl.exe` links without it and says so."""
    name = cc.stem.lower()
    pkg = tmp / f"win_norun_{name}"
    (pkg / "src").mkdir(parents=True)

    def write(path, text):
        (pkg / path).write_bytes(text.encode("utf-8"))

    manifest = """\
[package]
name = "win_norun"
version = "0.1.0"

[link]
c_sources = ["one.c", "two.c", "probe.c"]
"""
    write("pion.toml", manifest)
    write("one.h", "#define ONE 1\n")
    write("one.c", '#include "one.h"\nint one(void) { return ONE; }\nint __wrap_two(void) { return 1020; }\n')
    write("two.c", TWO_C_SRC)
    write("probe.c", """\
#if __has_include("made.h")
#include "made.h"
#else
#define MADE 100
#endif
int probe(void) { return MADE; }
""")
    write("src/main.pion", """\
extern "C" fn one() -> Int = "one"
extern "C" fn two() -> Int = "two"
extern "C" fn probe() -> Int = "probe"
fn sum() -> String { "sum=" + unsafe { one() + two() + probe() }.to_string() }
fn main(w : World) -> Unit { io_println(w, sum()) }
test "sum" (w : World) { io_println(w, sum()) }
""")
    wait_t0 = time.perf_counter()
    rt_obj = rt_future.result()
    if rt_obj is None:
        sys.exit(f"FAIL: WIN_NORUN_CSTUB {name}: missing pion_rt_msvc_*.o")
    wait_ms = int((time.perf_counter() - wait_t0) * 1000)
    print(f"[MSVC_TIMER] driver({name}) wait_rt={wait_ms}ms", file=out)
    env = dict(env, CC=str(cc), PION_RT_LIB=str(rt_obj), PION_CACHE_DIR=str(tmp / f"cas_norun_{name}"))

    def summarize_trace(trace):
        kept = []
        for raw in trace.splitlines():
            line = raw.strip()
            if (line.startswith("[cas] test=") or line.startswith("[cas] cstub overlap")
                    or line.startswith("[test] load=") or line.startswith("[test] bins ")
                    or line.startswith("warning:")):
                kept.append(line[:140])
                if len(kept) >= 6:
                    break
        return kept

    def step(case, args, want, total, warned=False):
        t_p0 = time.perf_counter()
        r = subprocess.run([pionc, "test", *args, pkg], env=env, capture_output=True)
        p_dur = time.perf_counter() - t_p0
        text = r.stdout.decode("utf-8", "replace")
        trace = r.stderr.decode("utf-8", "replace")

        def fail(why):
            print(text, trace, sep="\n", file=err)
            sys.exit(f"FAIL: WIN_NORUN_CSTUB {name}: {case}: {why}")

        if r.returncode:
            fail(f"rc={r.returncode}")
        got = tuple(len(re.findall(rf"\[cas\] cstub=.* {k} ", trace)) for k in ("MISS", "HIT"))
        if got != want:
            fail(f"C objects compiled and reused: {got}, want {want}")
        exe_suffix = ""
        if "--no-run" in args:
            exe = json.loads(text)["binaries"][0]["binary"]
            t_e0 = time.perf_counter()
            text = subprocess.check_output([exe, "0"], env=env, encoding="utf-8")
            exe_suffix = f" run={time.perf_counter() - t_e0:.2f}s"
        if f"sum={total}" not in text:
            fail(f"want sum={total}")
        if trace.count("warning: link.exe has no `--wrap`") != warned:
            fail(f"want {int(warned)} warning about --wrap")
        done = datetime.datetime.now().strftime("%H:%M:%S.%f")[:-4]
        print(
            f"[MSVC_TIMER] driver({name}) step '{case}' pionc={p_dur:.2f}s{exe_suffix} done={done}",
            file=out,
        )
        for line in summarize_trace(trace):
            print(f"[MSVC_TRACE] driver({name}) '{case}': {line}", file=out)
        print(f"[PASS] WIN_NORUN_CSTUB {name}: {case}: {got[0]} compiled, {got[1]} reused", file=out)

    t0 = int(time.time())
    cas_dir = tmp / f"cas_norun_{name}"
    norun = ["--no-run", "--json"]
    # Three C sources: --jobs 3 compiles the cold wave in one round instead of 2+1 under PION_JOBS=2.
    step("first --no-run", ["--jobs", "3", *norun], (3, 0), 121)
    ccver_dir = cas_dir / "ccver"
    ccver_n = len(list(ccver_dir.glob("*.txt"))) if ccver_dir.is_dir() else 0
    print(f"[MSVC_TIMER] driver({name}) ccver_files={ccver_n}", file=out)
    step("second --no-run", norun, (0, 3), 121)
    step("test after --no-run", [], (0, 3), 121)
    write("one.h", "#define ONE 5\n")
    step("header changed", norun, (1, 2), 125)
    write("made.h", "#define MADE 300\n")
    step("header found by __has_include added", norun, (1, 2), 325)
    write("pion.toml", manifest + 'flags = ["-Wl,--wrap=two"]\n')
    step("test after both, --wrap", [], (0, 3), 325 if name == "cl" else 1325, warned=name == "cl")
    t1 = int(time.time())
    if name == "cl":
        # MSVC cl.exe /Brepro replaces the wall-clock TimeDateStamp with a
        # deterministic content hash (not 0), while still recording /Fo in
        # .debug$S (S_OBJNAME). Verify pionc-built objects avoid the wall-clock
        # window; check_cl_repro verifies direct cl.exe /Brepro byte-identity.
        objs = sorted((cas_dir / "obj").glob("cstub_*.o"))
        if not objs:
            sys.exit(f"FAIL: WIN_NORUN_CSTUB cl: no cstub_*.o in {cas_dir / 'obj'}")
        lo, hi = t0 - 60, t1 + 60
        for op in objs:
            mach, ts, _ = read_coff_header(op, "WIN_NORUN_CSTUB cl")
            if mach not in (0x8664, 0xAA64, 0x014C):
                sys.exit(f"FAIL: WIN_NORUN_CSTUB cl: unexpected COFF machine 0x{mach:x} in {op.name}")
            if ts != 0 and lo <= ts <= hi:
                sys.exit(
                    f"FAIL: WIN_NORUN_CSTUB cl: COFF TimeDateStamp=0x{ts:08x} inside "
                    f"wall-clock window 0x{lo:08x}..0x{hi:08x} in {op.name}"
                )
        print(
            f"[PASS] WIN_NORUN_CSTUB cl: {len(objs)} pionc COFF .obj non-wall-clock",
            file=out,
        )
    else:
        assert_coff_zero_timestamp(cas_dir, f"WIN_NORUN_CSTUB {name}", out=out)


# The std e2e tests link MinGW. Also compile every Windows C source for the
# MSVC ABI, with the same CRT deprecation policy as pionc's runtime build.
def check_csrc(tmp, root, clang, env, out=sys.stdout, err=sys.stderr):
    start = time.perf_counter()
    sources = sorted(p for p in root.glob("std/*/csrc/*_win.c") if p.is_file())
    if not sources:
        sys.exit("FAIL: no std/*/csrc/*_win.c found for the MSVC compile check")

    def compile_one(i, src):
        pkg = src.parent.parent
        manifest = (pkg / "pion.toml").read_text(encoding="utf-8")
        cmd = [clang, "--target=x86_64-pc-windows-msvc", "-std=c11", "-Wall",
               "-Wextra", "-Werror", "-D_CRT_SECURE_NO_WARNINGS"]
        for include in re.findall(r'"-I([^"]+)"', manifest):
            cmd.extend(["-I", pkg / include])
        cmd.extend(["-c", src, "-o", tmp / f"msvc_csrc_{i}.obj"])
        print("[MSVC_CSRC]", src.relative_to(root).as_posix(), file=out)
        return subprocess.run(cmd, env=env, stderr=subprocess.PIPE)

    # Two workers overlap build 1's single-threaded runtime compile without
    # crowding the 4-vCPU runner while other background tasks run.
    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = {pool.submit(compile_one, i, src): src for i, src in enumerate(sources, 1)}
        for job in as_completed(jobs):
            result = job.result()
            if result.returncode:
                for other in jobs:
                    other.cancel()
                print(result.stderr.decode("utf-8", "replace"), file=err)
                sys.exit(f"FAIL: {jobs[job]} does not compile cleanly for the MSVC ABI")
    ms = int((time.perf_counter() - start) * 1000)
    print("[PASS] std/*/csrc/*_win.c MSVC ABI compile (x86_64-pc-windows-msvc, "
          f"-Wall -Wextra -Werror): {len(sources)} files in {ms} ms", file=out)


def main(args):
    # bg-lib.sh requires native Win32 Python. MSYS2 normally translates argv
    # for us; if conversion was disabled, convert all four paths in one go.
    if any(p.startswith("/") for p in args):
        args = subprocess.check_output(["cygpath", "-aw", *args], encoding="utf-8").splitlines()
    tmp, root, pionc, qbe = map(Path, args)
    tools = toolchain()
    if tools:
        llvm, env = tools
        check_builds(tmp, root, pionc, qbe, llvm, env)


if __name__ == "__main__":
    main(sys.argv[1:])
