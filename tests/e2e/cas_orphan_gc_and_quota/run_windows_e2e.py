#!/usr/bin/env python3
"""Windows-native E2E verification for CAS orphan GC, global LRU quota,
peer pin protection, junction cache root, and reparse boundary safety."""
import ctypes
import ctypes.wintypes as wt
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time


def run_pionc(pionc, args, cas_dir, extra_env=None):
    env = os.environ.copy()
    env["PION_CACHE_DIR"] = cas_dir
    if extra_env:
        env.update(extra_env)
    return subprocess.run(
        [pionc] + args,
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )


def create_junction(link_path, target_path):
    subprocess.run(
        ["cmd", "/c", "mklink", "/J", link_path, target_path],
        capture_output=True,
        text=True,
        check=True,
    )


def acquire_win_exclusive_lock(path):
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    GENERIC_READ = 0x80000000
    GENERIC_WRITE = 0x40000000
    FILE_SHARE_READ = 0x1
    FILE_SHARE_WRITE = 0x2
    FILE_SHARE_DELETE = 0x4
    OPEN_ALWAYS = 4
    FILE_ATTRIBUTE_NORMAL = 0x80
    LOCKFILE_EXCLUSIVE_LOCK = 0x2
    LOCKFILE_FAIL_IMMEDIATELY = 0x1

    class OVERLAPPED(ctypes.Structure):
        _fields_ = [
            ("Internal", ctypes.c_void_p),
            ("InternalHigh", ctypes.c_void_p),
            ("Offset", wt.DWORD),
            ("OffsetHigh", wt.DWORD),
            ("hEvent", wt.HANDLE),
        ]

    k32.CreateFileW.argtypes = [
        wt.LPCWSTR, wt.DWORD, wt.DWORD, ctypes.c_void_p, wt.DWORD, wt.DWORD, wt.HANDLE,
    ]
    k32.CreateFileW.restype = wt.HANDLE
    k32.LockFileEx.argtypes = [
        wt.HANDLE, wt.DWORD, wt.DWORD, wt.DWORD, wt.DWORD, ctypes.POINTER(OVERLAPPED),
    ]
    k32.LockFileEx.restype = wt.BOOL
    k32.UnlockFileEx.argtypes = [
        wt.HANDLE, wt.DWORD, wt.DWORD, wt.DWORD, ctypes.POINTER(OVERLAPPED),
    ]
    k32.UnlockFileEx.restype = wt.BOOL
    k32.CloseHandle.argtypes = [wt.HANDLE]
    k32.CloseHandle.restype = wt.BOOL

    h = k32.CreateFileW(
        path,
        GENERIC_READ | GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        None,
        OPEN_ALWAYS,
        FILE_ATTRIBUTE_NORMAL,
        None,
    )
    INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
    assert h and h != INVALID_HANDLE_VALUE, f"CreateFileW failed: err={ctypes.get_last_error()}"
    ov = OVERLAPPED()
    ok = k32.LockFileEx(h, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, ctypes.byref(ov))
    assert ok, f"LockFileEx failed: err={ctypes.get_last_error()}"
    return (k32, h, ov)


def release_win_lock(tok):
    k32, h, ov = tok
    k32.UnlockFileEx(h, 0, 1, 0, ctypes.byref(ov))
    k32.CloseHandle(h)


def main():
    if len(sys.argv) < 2:
        print("usage: run_windows_e2e.py <path-to-pionc.exe>", file=sys.stderr)
        sys.exit(2)
    pionc = os.path.abspath(sys.argv[1])
    tmp = tempfile.mkdtemp(prefix="pion_win_cas_")
    try:
        # 1. Normal quota eviction + exact `.exe` key indexing on Windows
        cas1 = os.path.join(tmp, "cas1")
        os.makedirs(cas1, exist_ok=True)
        src1 = os.path.join(tmp, "a.pion")
        src2 = os.path.join(tmp, "b.pion")
        with open(src1, "w", encoding="utf-8") as f:
            f.write('fn main(w : World) -> Unit { io_println(w, "win_cas_a") }\n')
        with open(src2, "w", encoding="utf-8") as f:
            f.write('fn main(w : World) -> Unit { io_println(w, "win_cas_b") }\n')
        r1 = run_pionc(pionc, ["run", src1], cas1)
        assert r1.stdout.strip() == "win_cas_a", r1.stdout
        r2 = run_pionc(pionc, ["run", src2], cas1)
        assert r2.stdout.strip() == "win_cas_b", r2.stdout
        idx_lines = [l.split("\t")[0] for l in open(os.path.join(cas1, "index.tsv"), encoding="utf-8") if l.strip()]
        assert any(k.startswith("nativebin:") and k.endswith(".exe") for k in idx_lines), f"missing .exe nativebin key: {idx_lines}"
        pr1 = run_pionc(pionc, ["cache", "prune", "--json"], cas1, {"PION_CACHE_MAX_KB": "1"})
        info1 = json.loads(pr1.stdout)
        assert info1["ok"] is True and info1["evicted"] >= 2 and info1["failed_evictions"] == 0 and info1["after_bytes"] <= info1["max_bytes"], info1
        bin_rem = [f for f in os.listdir(os.path.join(cas1, "bin")) if f.endswith(".exe")]
        assert len(bin_rem) == 0, f"Windows quota eviction left .exe files: {bin_rem}"

        # 2. Global LRU quota: 0 evictions under budget, same-ts tie-break evicts binaries first
        cas2 = os.path.join(tmp, "cas2")
        os.makedirs(os.path.join(cas2, "obj"), exist_ok=True)
        os.makedirs(os.path.join(cas2, "bin"), exist_ok=True)
        obj_p = os.path.join(cas2, "obj", "win_obj_1.o")
        b1_p = os.path.join(cas2, "bin", "win_bin_1.exe")
        b2_p = os.path.join(cas2, "bin", "win_bin_2.exe")
        for p, sz in [(obj_p, 30 * 1024), (b1_p, 20 * 1024), (b2_p, 20 * 1024)]:
            with open(p, "wb") as f:
                f.write(b"W" * sz)
        with open(os.path.join(cas2, "index.tsv"), "w", encoding="utf-8", newline="\n") as f:
            f.write(f"win_obj_1\t{30*1024}\t100\n")
            f.write(f"nativebin:win_bin_1.exe\t{20*1024}\t200\n")
            f.write(f"nativebin:win_bin_2.exe\t{20*1024}\t300\n")
        pr2 = run_pionc(pionc, ["cache", "prune", "--json"], cas2, {"PION_CACHE_MAX_KB": "100"})
        info2 = json.loads(pr2.stdout)
        assert info2["ok"] is True and info2["evicted"] == 0 and info2["failed_evictions"] == 0, info2
        assert os.path.isfile(obj_p) and os.path.isfile(b1_p) and os.path.isfile(b2_p), "under-budget prune evicted entries"
        # Over budget with same-timestamp tie (total=110KB > 100KB, all ts=500): binaries evicted first
        obj2_p = os.path.join(cas2, "obj", "win_obj_2.o")
        with open(obj2_p, "wb") as f:
            f.write(b"W" * (40 * 1024))
        with open(os.path.join(cas2, "index.tsv"), "w", encoding="utf-8", newline="\n") as f:
            f.write(f"win_obj_1\t{30*1024}\t500\n")
            f.write(f"win_obj_2\t{40*1024}\t500\n")
            f.write(f"nativebin:win_bin_1.exe\t{20*1024}\t500\n")
            f.write(f"nativebin:win_bin_2.exe\t{20*1024}\t500\n")
        pr2b = run_pionc(pionc, ["cache", "prune", "--json"], cas2, {"PION_CACHE_MAX_KB": "100"})
        info2b = json.loads(pr2b.stdout)
        assert info2b["ok"] is True and info2b["evicted"] == 2 and info2b["failed_evictions"] == 0, info2b
        assert os.path.isfile(obj_p) and os.path.isfile(obj2_p), "reusable obj evicted before tied binaries"
        assert not os.path.exists(b1_p) and not os.path.exists(b2_p), "tied binaries not evicted first"

        # 3. Orphan sweep + active peer pin lock + junction root + reparse boundary safety
        cas3_real = os.path.join(tmp, "cas3_real")
        cas3_junc = os.path.join(tmp, "cas3_junc")
        ext_dir = os.path.join(tmp, "ext_target")
        os.makedirs(os.path.join(cas3_real, "obj"), exist_ok=True)
        os.makedirs(os.path.join(cas3_real, "pins"), exist_ok=True)
        os.makedirs(ext_dir, exist_ok=True)
        ext_file = os.path.join(ext_dir, "keep.bin")
        with open(ext_file, "wb") as f:
            f.write(b"E" * 524288)
        create_junction(cas3_junc, cas3_real)
        create_junction(os.path.join(cas3_real, "obj", "ext_reparse"), ext_dir)

        old_t = time.time() - 7200
        # Empty: no key owns it as an artifact, so it is swept (a non-empty named
        # artifact would be adopted into the index instead).
        orphan_p = os.path.join(cas3_real, "obj", "win_stale_orphan.o")
        with open(orphan_p, "wb") as f:
            pass
        os.utime(orphan_p, (old_t, old_t))

        tmp_p = os.path.join(cas3_real, "obj", "active.o.tmp.1234.1")
        with open(tmp_p, "wb") as f:
            f.write(b"T" * 1024)
        os.utime(tmp_p, (old_t, old_t))

        peer_key = "win_peer_pinned"
        peer_obj = os.path.join(cas3_real, "obj", peer_key + ".o")
        with open(peer_obj, "wb") as f:
            f.write(b"P" * 2048)
        os.utime(peer_obj, (old_t, old_t))
        peer_crlf_key = "win_peer_pinned_crlf"
        peer_crlf_obj = os.path.join(cas3_real, "obj", peer_crlf_key + ".o")
        with open(peer_crlf_obj, "wb") as f:
            f.write(b"Q" * 2048)
        os.utime(peer_crlf_obj, (old_t, old_t))
        with open(os.path.join(cas3_real, "pins", "peer.pin"), "wb") as f:
            f.write((peer_key + "\n" + peer_crlf_key + "\r\n").encode("utf-8"))
        lk_tok = acquire_win_exclusive_lock(os.path.join(cas3_real, "pins", "peer.pin.lock"))
        try:
            pr3 = run_pionc(pionc, ["cache", "prune", "--json"], cas3_junc)
            info3 = json.loads(pr3.stdout)
            assert info3["ok"] is True and info3["orphans_removed"] >= 1, info3
            assert not os.path.exists(orphan_p), "stale orphan survived prune through junction root"
            assert os.path.isfile(tmp_p), "active .tmp. file was prematurely swept"
            assert os.path.isfile(peer_obj), "active peer-pinned .o (LF) was swept on Windows"
            assert os.path.isfile(peer_crlf_obj), "active peer-pinned .o (CRLF) was swept on Windows"
            assert os.path.isfile(ext_file), "reparse junction external file was touched!"
            st3 = run_pionc(pionc, ["cache", "stats", "--json"], cas3_junc)
            st_info = json.loads(st3.stdout)
            assert st_info["obj"]["bytes"] < 262144, f"cache stats followed reparse junction: {st_info}"
        finally:
            release_win_lock(lk_tok)

        # 4. Automatic post-run sweep adopts restored cross-toolchain obj/cstub_* and obj/rc_*
        cas4 = os.path.join(tmp, "cas4_adopt")
        os.makedirs(os.path.join(cas4, "obj"), exist_ok=True)
        h64 = "0123456789abcdef" * 4
        cstub_o = os.path.join(cas4, "obj", f"cstub_{h64}.o")
        cstub_d = os.path.join(cas4, "obj", f"cstub_dep_{h64}.deps")
        rc_res = os.path.join(cas4, "obj", f"rc_{h64}.res")
        stale_bad = os.path.join(cas4, "obj", "win_bad_orphan.o")
        zero_cstub = os.path.join(cas4, "obj", f"cstub_{'0' * 64}.o")
        for p, data in [
            (cstub_o, b"O" * 2048),
            (cstub_d, b"v3\n"),
            (rc_res, b"R" * 1024),
            (stale_bad, b"X" * 1024),
            (zero_cstub, b""),
        ]:
            with open(p, "wb") as f:
                f.write(data)
            os.utime(p, (old_t, old_t))
        run_pionc(pionc, ["build", src1, "-o", os.path.join(tmp, "hello_adopt.exe")], cas4)
        assert os.path.isfile(cstub_o) and os.path.getsize(cstub_o) == 2048
        assert os.path.isfile(cstub_d) and os.path.getsize(cstub_d) == 3
        assert os.path.isfile(rc_res) and os.path.getsize(rc_res) == 1024
        assert os.path.isfile(stale_bad), "stale named artifact was swept instead of adopted on Windows"
        assert not os.path.exists(zero_cstub), "0-byte cstub survived auto sweep on Windows"
        idx4 = {}
        with open(os.path.join(cas4, "index.tsv"), "r", encoding="utf-8") as f:
            for line in f:
                parts = line.rstrip("\r\n").split("\t")
                if len(parts) == 3:
                    idx4[parts[0]] = int(parts[1])
        assert idx4.get(f"cstub_{h64}") == 2048, idx4
        assert idx4.get(f"cstub_dep_{h64}") == 3, idx4
        assert idx4.get(f"rc_{h64}") == 1024, idx4
        assert idx4.get("win_bad_orphan") == 1024, idx4

        print("[PASS] Windows CAS E2E (eviction, global LRU + tie-break, peer pin, junction root, reparse boundary, cstub/rc adopt)")
    finally:
        # Remove junctions before rmtree so external dirs are untouched cleanly
        for j in (
            os.path.join(tmp, "cas3_real", "obj", "ext_reparse"),
            os.path.join(tmp, "cas3_junc"),
        ):
            if os.path.exists(j):
                try:
                    os.rmdir(j)
                except OSError:
                    pass
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
