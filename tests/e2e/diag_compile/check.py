from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import threading

pionc = Path(sys.argv[1]).resolve()


def normalize_native_bytes(data: bytes) -> bytes:
    # Windows PE linkers (MinGW ld / lld) embed wall-clock COFF TimeDateStamp (and optional CheckSum).
    if sys.platform != "win32" or len(data) < 0x40 or data[:2] != b"MZ":
        return data
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if pe + 24 + 68 <= len(data) and data[pe:pe + 4] == b"PE\x00\x00":
        buf = bytearray(data)
        buf[pe + 8:pe + 12] = b"\x00\x00\x00\x00"
        buf[pe + 24 + 64:pe + 24 + 68] = b"\x00\x00\x00\x00"
        return bytes(buf)
    return data


def make_pkg_src(dir_path: Path, count: int = 10) -> Path:
    dir_path.mkdir(parents=True, exist_ok=True)
    main = dir_path / "main.pion"
    main.write_text("pub fn main(world : World) -> Int { 0 }\n")
    for i in range(count - 1):
        (dir_path / f"unit{i}.pion").write_text(f"pub fn unit{i}() -> Int {{ {i} }}\n")
    return main


def worker_count() -> int:
    raw = os.environ.get("PION_JOBS", "").strip()
    if raw.isdigit() and int(raw) >= 1:
        n = int(raw)
        if n == 1:
            return 1
    return max(1, min(4, os.cpu_count() or 1))


with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    count = 10
    src = root / "src"
    main = make_pkg_src(src, count)
    ro_src = root / "ro_src"
    make_pkg_src(ro_src, count)
    ro_sym_src = root / "ro_sym_src"
    make_pkg_src(ro_sym_src, count)
    single = root / "single.pion"
    single.write_text("pub fn main(w : World) -> Int { 0 }\n")
    bad_fn = root / "bad_fn.pion"
    bad_fn.write_text("pub fn main(w : World) -> Int { missing_fn_r5() }\n")
    big = root / "big_src"
    big.mkdir()
    (big / "main.pion").write_text("pub fn main(world : World) -> Int { 0 }\n")
    for i in range(6):
        body = "".join(
            f"pub fn big{i}_f{j}() -> Int {{\n  let mut acc = {j}\n  let mut k = 0\n  while k < {j + 3} {{\n    acc = acc + k * {i + 1}\n    k = k + 1\n  }}\n  acc\n}}\n"
            for j in range(40)
        )
        (big / f"big{i}.pion").write_text(body)

    max_workers = worker_count()
    env = dict(os.environ, PION_CACHE_DIR=str(root / "cas"), PION_TEST_STAT_RACY_MS="0")
    env.pop("PION_DIAG_COMPILE", None)
    # The emit mode and worker count come only from each build's own arguments.
    env.pop("PION_NO_FORK_EMIT", None)
    env.pop("PION_JOBS", None)
    multi_core = (os.cpu_count() or 1) >= 2
    exe_ext = ".exe" if sys.platform == "win32" else ""
    probe_lo = root / "case_probe_r7.tmp"
    probe_lo.write_text("x", encoding="utf-8")
    fs_case_insensitive = (root / "CASE_PROBE_R7.TMP").exists()
    probe_lo.unlink()

    # The critical path tiles the driver's wall time: measured serial stages, the
    # driver gaps (`cas_prep` / `cas_post`) and, when units compiled in parallel,
    # the wave (`parallel_wave`). The last unit's emit/inline_rc/qbe lie inside
    # the wave and are not counted again, so `covered + unattributed == wall`.
    def check_timeline(doc, want_mode=None, is_workspace=False):
        crit = doc["critical_path"]
        wall = doc["wall_ms"]
        unattributed = crit["unattributed_ms"]
        assert isinstance(unattributed, int) and 0 <= unattributed <= wall, doc
        wave = crit["parallel_wave"]
        stages = [k for k, v in crit.items() if isinstance(v, dict) and k != "parallel_wave"]
        skip = {"emit", "inline_rc", "qbe"} if wave is not None else set()
        # A workspace build's `workspace_objects` is the overview total of its
        # `ws_*` stages and package wave: never counted. Other builds carry no
        # `ws_*` key at all.
        if is_workspace:
            skip.add("workspace_objects")
            assert crit["ws_load"] is not None, doc
        else:
            assert not any(k.startswith("ws_") for k in crit), doc
        covered = sum(crit[k]["ms"] for k in stages if k not in skip)
        if wave is not None:
            covered += wave["ms"]
        assert covered <= wall and covered + unattributed == wall, (covered, doc)
        if want_mode is not None:
            assert wave is not None and wave["mode"] == want_mode, (want_mode, doc)
        if wave is None:
            return
        if is_workspace:
            assert wave["mode"] in ("ws_fork_pool", "ws_workers", "ws_serial") and wave["workers"] >= 1, doc
            assert (wave["emitters"] > 0) == (wave["mode"] == "ws_fork_pool"), doc
            return
        assert wave["mode"] in ("fork", "thread", "serial"), doc
        assert wave["units"] >= 1 and wave["workers"] >= 1, doc
        assert (wave["emitters"] > 0) == (wave["mode"] == "fork"), doc
        assert 0 <= wave["start_ms"] <= wave["end_ms"] <= wall, doc
        assert wave["ms"] == wave["end_ms"] - wave["start_ms"], doc
        assert wave["fork_setup_ms"] >= 0 and wave["pin_ms"] >= 0, doc
        assert wave["fork_setup_ms"] + wave["pin_ms"] <= wave["ms"], doc
        assert wave["measured_units"] <= wave["units"], doc
        for key, unit_key in (("cpu_emit_ms", "emit_ms"), ("cpu_rc_ms", "inline_rc_ms"), ("cpu_qbe_ms", "qbe_ms")):
            assert wave[key] >= sum(u[unit_key] for u in doc["top_units"]), (key, doc)
        for u in doc["top_units"]:
            assert wave["start_ms"] <= u["start_ms"] <= u["end_ms"] <= wave["end_ms"], (u, doc)
            # Emission ends before QBE starts on every path (whole-ms clock readings).
            assert u["end_ms"] - u["start_ms"] >= u["emit_ms"] + u["qbe_ms"], (u, doc)

    def build(label, *, diag=None, by_env=False, wasm=False, racy=False, no_fork=False, cas_dir=None, extra_args=(), target_path=None, is_workspace=False, work_dir=None):
        extension = ".wasm" if wasm else exe_ext
        out_root = work_dir if work_dir is not None else root
        out_root.mkdir(parents=True, exist_ok=True)
        dest = out_root / (label + extension)
        output = out_root / ("built" + extension)
        argv = [pionc, "build", *extra_args]
        if "-o" not in extra_args and "--emit-ssa" not in extra_args and "--emit-staticlib" not in extra_args:
            argv += ["-o", output]
        call_env = dict(env)
        if cas_dir is not None:
            call_env["PION_CACHE_DIR"] = str(cas_dir)
        if racy:
            call_env["PION_TEST_STAT_RACY_MS"] = "600000"
        if no_fork:
            call_env["PION_NO_FORK_EMIT"] = "1"
        if wasm:
            argv += ["--target", "wasm32"]
        # Never read the previous build's output back as this one's.
        output.unlink(missing_ok=True)
        if diag:
            if by_env:
                call_env["PION_DIAG_COMPILE"] = str(diag)
            else:
                argv.append(f"--diag-compile={diag}")
        subprocess.run([*argv, target_path or src], env=call_env, check=True, timeout=60)
        if output.exists() and "-o" not in extra_args and "--emit-ssa" not in extra_args and "--emit-staticlib" not in extra_args:
            dest.write_bytes(output.read_bytes())
        if diag is None:
            return dest, None
        result = diag.read_text(encoding="utf-8")
        assert len(result.splitlines()) <= 40
        document = json.loads(result)
        assert document["schema"] == "pionc.diag.compile.v1", document
        assert document["ok"] and document["wall_ms"] >= 0
        assert sum(document["cas"]["miss_reasons"].values()) == document["cas"]["miss"]
        check_timeline(document, is_workspace=is_workspace)
        return dest, document

    stop = threading.Event()
    tasks = []

    def submit_task(pool, fn, *args):
        def wrapped():
            if stop.is_set():
                return None
            try:
                return fn(*args)
            except BaseException:
                stop.set()
                raise

        fut = pool.submit(wrapped)
        tasks.append(fut)
        return fut

    def task_main_chain():
        work = root / "w_main"
        cas = root / "cas_main"
        main_src = work / "src"
        make_pkg_src(main_src, count)
        cold_on, report = build("cold_on", diag=root / "cold.json", cas_dir=cas, work_dir=work, target_path=main_src)
        assert report["cas"]["miss_reasons"] == {"cold": count}, report
        for phase in ["parse", "typecheck", "sig"]:
            assert report["critical_path"][phase] is not None
        assert len(report["top_units"]) == 5, report
        assert report["critical_path"]["tail_unit"], report

        # Warm CAS hits: warm-on == warm-off on all OSes (both copy the cached binary).
        warm_on, report = build("warm_on", diag=root / "warm.json", by_env=True, cas_dir=cas, work_dir=work, target_path=main_src)
        assert report["cas"]["hit"] == count and report["cas"]["miss"] == 0, report
        warm_off, _ = build("warm_off", cas_dir=cas, work_dir=work, target_path=main_src)
        warm_on_bytes = warm_on.read_bytes()
        assert warm_on_bytes == warm_off.read_bytes(), "warm native output bytes changed under --diag-compile"
        cold_on_bytes = cold_on.read_bytes()
        if sys.platform != "darwin":
            assert normalize_native_bytes(cold_on_bytes) == normalize_native_bytes(warm_on_bytes), "cold vs warm native output bytes changed"

        # Output overlap rejected without clobbering existing binary.
        collision = subprocess.run(
            [pionc, "build", f"--diag-compile={warm_off}", "-o", warm_off, main_src],
            env=dict(env, PION_CACHE_DIR=str(cas)),
            check=False,
        )
        assert collision.returncode != 0
        assert warm_off.read_bytes() == warm_on_bytes

        changed = main_src / "unit0.pion"
        changed.write_text("pub fn unit0() -> Int { 5 }\npub fn added() -> Int { 1 }\n")
        _, report = build("changed", diag=root / "changed.json", cas_dir=cas, work_dir=work, target_path=main_src)
        reasons = report["cas"]["miss_reasons"]
        if sys.platform != "win32":
            assert reasons.get("src_changed") == 1, report
            assert reasons.get("dep_sig_changed") == count - 1, report
        else:
            assert report["cas"]["miss"] == count, report

        changed.touch()
        _, report = build("racy", diag=root / "racy.json", racy=True, cas_dir=cas, work_dir=work, target_path=main_src)
        if sys.platform != "win32":
            assert report["cas"]["racy_stat_reads"] > 0, report
        assert report["cas"]["hit"] == count, report
        return cold_on_bytes

    def task_cold_off():
        # Independent clean CAS with diagnostics off: cold-on == cold-off on all OSes (ignoring Windows PE timestamp).
        cold_off, _ = build("cold_off", cas_dir=root / "cas_cold_off", work_dir=root / "w_cold_off")
        return cold_off.read_bytes()

    def task_thread_on():
        # Explicit threaded unit path (`PION_NO_FORK_EMIT=1`): must still emit per-unit timings.
        thread_on, thread_report = build(
            "thread_cold", diag=root / "thread.json", no_fork=True, cas_dir=root / "cas_thread", work_dir=root / "w_thread_on"
        )
        assert len(thread_report["top_units"]) == 5, thread_report
        assert thread_report["critical_path"]["tail_unit"], thread_report
        if multi_core:
            check_timeline(thread_report, "thread")
        return thread_on.read_bytes()

    def task_thread_off():
        thread_off, _ = build(
            "thread_cold_off", no_fork=True, cas_dir=root / "cas_thread_off", work_dir=root / "w_thread_off"
        )
        return thread_off.read_bytes()

    # Forked emit workers need >= 16 KiB of missed source on narrow hosts
    # (`drv_fork_unit_emitters`): a larger package takes the fork path on POSIX,
    # the same package under `PION_NO_FORK_EMIT=1` the threaded one, all four
    # builds (fork/thread x diagnostics on/off) link the same bytes.
    def task_big_one(label, use_diag, no_fork, want_mode):
        diag_path = root / f"{label}.json" if use_diag else None
        out, doc = build(
            label,
            diag=diag_path,
            no_fork=no_fork,
            cas_dir=root / f"cas_{label}",
            target_path=big,
            work_dir=root / f"w_{label}",
        )
        if use_diag and multi_core:
            check_timeline(doc, want_mode)
            assert doc["critical_path"]["parallel_wave"]["measured_units"] == 7, doc
            assert len(doc["top_units"]) == 5, doc
        return normalize_native_bytes(out.read_bytes())

    def task_ssa():
        # Single-file `--emit-ssa` must report `native_ssa` on both cold miss and warm hit.
        ssa_out = root / "single.ssa"
        ssa_cas = root / "cas_ssa"
        _, ssa_cold = build(
            "ssa_cold", diag=root / "ssa_cold.json", cas_dir=ssa_cas, extra_args=("--emit-ssa", str(ssa_out)), target_path=single, work_dir=root / "w_ssa"
        )
        assert ssa_cold["cas"]["scope"] == "native_ssa" and ssa_cold["cas"]["miss"] == 1, ssa_cold
        _, ssa_warm = build(
            "ssa_warm", diag=root / "ssa_warm.json", cas_dir=ssa_cas, extra_args=("--emit-ssa", str(ssa_out)), target_path=single, work_dir=root / "w_ssa"
        )
        assert ssa_warm["cas"]["scope"] == "native_ssa" and ssa_warm["cas"]["hit"] == 1, ssa_warm

    def task_ws_vws():
        # Workspace `--emit-staticlib` must record non-null `workspace_objects`.
        ws_dir = root / "ws_pkg"
        (ws_dir / "src").mkdir(parents=True)
        (ws_dir / "pion.toml").write_text('[package]\nname = "ws_pkg"\nversion = "0.1.0"\n')
        (ws_dir / "src" / "lib.pion").write_text("pub fn answer() -> Int { 42 }\n")
        ws_lib_path = root / "libws.a"
        _, ws_rep = build(
            "ws_lib",
            diag=root / "ws_lib.json",
            cas_dir=root / "cas_ws",
            extra_args=("--emit-staticlib", str(ws_lib_path)),
            target_path=ws_dir,
            is_workspace=True,
            work_dir=root / "w_ws",
        )
        assert ws_rep["critical_path"]["workspace_objects"] is not None, ws_rep
        assert ws_rep["critical_path"]["ws_load"] is not None and [u["unit"] for u in ws_rep["top_units"]] == ["ws_pkg"], ws_rep

        # Virtual workspace member build: outer workspace pion.toml/pion.lock, external path dep,
        # native c_sources, project C headers, and [link].objects must all be protected.
        vws = root / "vws"
        (vws / "app" / "src").mkdir(parents=True)
        ext_dep = root / "ext_dep"
        (ext_dep / "src").mkdir(parents=True)
        vws_toml = vws / "pion.toml"
        vws_toml_bytes = b'[workspace]\nmembers = ["app"]\n'
        vws_toml.write_bytes(vws_toml_bytes)
        vws_lock = vws / "pion.lock"
        vws_lock_bytes = b"version = 1\n"
        vws_lock.write_bytes(vws_lock_bytes)
        ext_toml = ext_dep / "pion.toml"
        ext_toml_bytes = b'[package]\nname = "ext_dep"\nversion = "0.1.0"\n'
        ext_toml.write_bytes(ext_toml_bytes)
        ext_lib = ext_dep / "src" / "lib.pion"
        ext_lib_bytes = b"pub fn ext_val() -> Int { 7 }\n"
        ext_lib.write_bytes(ext_lib_bytes)
        app_h = vws / "app" / "native_helper.h"
        app_h_bytes = b"#define PION_DIAG_HELPER_VAL 7\n"
        app_h.write_bytes(app_h_bytes)
        app_c = vws / "app" / "native_helper.c"
        app_c_bytes = b'#include "native_helper.h"\nint pion_diag_c_stub(void) { return PION_DIAG_HELPER_VAL; }\n'
        app_c.write_bytes(app_c_bytes)
        link_obj = vws / "app" / "extra_link.a"
        link_obj_bytes = ws_lib_path.read_bytes()
        link_obj.write_bytes(link_obj_bytes)
        (vws / "app" / "pion.toml").write_text(
            '[package]\nname = "app"\nversion = "0.1.0"\n'
            '[dependencies]\next_dep = { path = "../../ext_dep" }\n'
            '[link]\nc_sources = ["native_helper.c"]\nobjects = ["extra_link.a"]\n',
            encoding="utf-8",
        )
        (vws / "app" / "src" / "main.pion").write_text(
            'import "ext_dep"\npub fn main(w : World) -> Int { ext_dep::ext_val() - 7 }\n',
            encoding="utf-8",
        )
        vws_env = dict(env, PION_CACHE_DIR=str(root / "cas_vws"))
        ext_out = root / ("vws_out" + exe_ext)
        vws_ok_diag = root / "vws_ok.json"
        vws_ok = subprocess.run(
            [pionc, "build", "--package", "app", f"--diag-compile={vws_ok_diag}", "-o", ext_out, vws],
            env=vws_env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert vws_ok.returncode == 0, vws_ok
        assert json.loads(vws_ok_diag.read_text(encoding="utf-8"))["ok"] is True

        def check_protected(idx, protected_file, orig_bytes):
            res = subprocess.run(
                [pionc, "build", "--package", "app", f"--diag-compile={protected_file}", "-o", root / f"vws_prot_{idx}{exe_ext}", vws],
                env=dict(env, PION_CACHE_DIR=str(root / f"cas_vws_prot_{idx}")),
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            assert res.returncode != 0, f"expected conflict error for {protected_file}"
            assert "overlaps" in res.stderr, f"expected overlap error for {protected_file}, got {res.stderr!r}"
            assert protected_file.read_bytes() == orig_bytes, f"overwrote {protected_file}!"

        protected_items = [
            (vws_toml, vws_toml_bytes),
            (vws_lock, vws_lock_bytes),
            (ext_toml, ext_toml_bytes),
            (ext_lib, ext_lib_bytes),
            (app_c, app_c_bytes),
            (app_h, app_h_bytes),
            (link_obj, link_obj_bytes),
        ]
        # Run overlap checks in parallel using a dedicated pool only when max_workers > 1
        # so we do not deadlock waiting on the outer pool.
        if max_workers > 1:
            with ThreadPoolExecutor(max_workers=min(max_workers, len(protected_items))) as sub:
                futs = [sub.submit(check_protected, i, pf, ob) for i, (pf, ob) in enumerate(protected_items)]
                for f in futs:
                    f.result()
        else:
            for i, (pf, ob) in enumerate(protected_items):
                check_protected(i, pf, ob)

        # External path dep failure (broken pion.toml): must still protect external pion.toml
        # AND preserve any unknown pre-existing file on an incomplete build!
        broken_ext_bytes = b"[package\nbroken toml\n"
        ext_toml.write_bytes(broken_ext_bytes)
        unknown_existing = root / "keep_me.txt"
        unknown_bytes = b"important unrelated user data\n"
        unknown_existing.write_bytes(unknown_bytes)

        def check_broken_ext(idx, guard_file, orig_bytes):
            fail_ext = subprocess.run(
                [pionc, "build", "--package", "app", f"--diag-compile={guard_file}", "-o", root / f"vws_bext_{idx}{exe_ext}", vws],
                env=dict(env, PION_CACHE_DIR=str(root / f"cas_vws_bext_{idx}")),
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            assert fail_ext.returncode != 0
            assert "overlaps" in fail_ext.stderr, fail_ext.stderr
            assert guard_file.read_bytes() == orig_bytes, f"overwrote {guard_file} on incomplete build!"

        if max_workers > 1:
            with ThreadPoolExecutor(max_workers=2) as sub:
                f1 = sub.submit(check_broken_ext, 0, ext_toml, broken_ext_bytes)
                f2 = sub.submit(check_broken_ext, 1, unknown_existing, unknown_bytes)
                f1.result()
                f2.result()
        else:
            check_broken_ext(0, ext_toml, broken_ext_bytes)
            check_broken_ext(1, unknown_existing, unknown_bytes)

    def task_wasm_on():
        wasm_on, report = build("wasm_on", diag=root / "wasm.json", wasm=True, cas_dir=root / "cas_wasm_on", work_dir=root / "w_wasm_on", target_path=ro_src)
        assert report["critical_path"]["wasm_compile"] is not None
        assert report["critical_path"]["wasm_outline"] is not None
        return wasm_on.read_bytes()

    def task_wasm_off():
        wasm_off, _ = build("wasm_off", wasm=True, cas_dir=root / "cas_wasm_off", work_dir=root / "w_wasm_off", target_path=ro_src)
        return wasm_off.read_bytes()

    def task_src_col():
        # Directory build: pointing `--diag-compile` at a loaded member source file must NEVER overwrite it
        # on either valid or failing builds.
        ro_main = ro_src / "main.pion"
        main_orig = ro_main.read_bytes()
        src_col = subprocess.run(
            [pionc, "build", f"--diag-compile={ro_main}", "-o", root / "col_out", ro_src],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_src_col")),
            check=False,
        )
        assert src_col.returncode != 0
        assert ro_main.read_bytes() == main_orig, "loaded source file was overwritten by --diag-compile!"

    def task_broken_dir():
        broken_dir = root / "broken_src"
        broken_dir.mkdir()
        broken_main = broken_dir / "main.pion"
        broken_text = b"pub fn main(w : World) -> Int { syntax error !!! }\n"
        broken_main.write_bytes(broken_text)
        broken_col = subprocess.run(
            [pionc, "build", f"--diag-compile={broken_main}", "-o", root / "broken_out", broken_dir],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_broken_dir")),
            check=False,
        )
        assert broken_col.returncode != 0
        assert broken_main.read_bytes() == broken_text, "failed build overwrote member source file!"

    def task_web_rt_fail():
        # `--emit-web-rt` failure after Wasm emit must be reflected as `ok: false` in the report.
        web_rt_fail_diag = root / "web_rt_fail.json"
        bad_web_rt = root / "bad_web_rt_fail.mjs"
        bad_web_rt.write_bytes(b"// invalid web rt abi\n")
        web_rt_env = dict(env, PION_CACHE_DIR=str(root / "cas_web_rt_fail"), PION_WASM_WEB_RT=str(bad_web_rt))
        web_rt_fail = subprocess.run(
            [
                pionc,
                "build",
                "--target",
                "wasm32",
                "--emit-web-rt",
                str(root / "out_web_rt.mjs"),
                f"--diag-compile={web_rt_fail_diag}",
                "-o",
                root / "web_rt_fail.wasm",
                ro_src,
            ],
            env=web_rt_env,
            check=False,
        )
        assert web_rt_fail.returncode != 0
        web_rt_doc = json.loads(web_rt_fail_diag.read_text(encoding="utf-8"))
        assert web_rt_doc["ok"] is False, web_rt_doc

    def task_web_rt_src_col():
        # Pointing `--diag-compile` at the `PION_WASM_WEB_RT` source file must NEVER overwrite it.
        bad_web_rt = root / "bad_web_rt_col.mjs"
        bad_web_rt_bytes = b"// invalid web rt abi\n"
        bad_web_rt.write_bytes(bad_web_rt_bytes)
        web_rt_env = dict(env, PION_CACHE_DIR=str(root / "cas_web_rt_col"), PION_WASM_WEB_RT=str(bad_web_rt))
        web_rt_src_col = subprocess.run(
            [
                pionc,
                "build",
                "--target",
                "wasm32",
                "--emit-web-rt",
                str(root / "out_web_rt2.mjs"),
                f"--diag-compile={bad_web_rt}",
                "-o",
                root / "web_rt_fail2.wasm",
                ro_src,
            ],
            env=web_rt_env,
            check=False,
        )
        assert web_rt_src_col.returncode != 0
        assert bad_web_rt.read_bytes() == bad_web_rt_bytes, "overwrote PION_WASM_WEB_RT source file!"

    def task_case_linux():
        # Case-sensitivity: distinct `Program` vs `program` must succeed on case-sensitive Linux.
        case_dir = root / "case_dir"
        case_dir.mkdir()
        case_bin = case_dir / "Program"
        case_diag = case_dir / "program"
        case_res = subprocess.run(
            [pionc, "build", f"--diag-compile={case_diag}", "-o", case_bin, single],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_case_linux")),
            check=False,
        )
        assert case_res.returncode == 0, case_res
        assert case_bin.exists() and case_diag.exists()
        assert json.loads(case_diag.read_text(encoding="utf-8"))["ok"] is True

    def task_spoof_json():
        # Unrelated JSON that merely contains ok/critical_path/cas (without exact schema) MUST NOT be overwritten,
        # even on a successful build.
        spoof_json = root / "spoof_other_tool.json"
        spoof_bytes = b'{"ok":true,"critical_path":{},"cas":{}}\n'
        spoof_json.write_bytes(spoof_bytes)
        spoof_res = subprocess.run(
            [pionc, "build", f"--diag-compile={spoof_json}", "-o", root / "spoof_out", single],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_spoof")),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert spoof_res.returncode != 0
        assert "overlaps" in spoof_res.stderr, spoof_res.stderr
        assert spoof_json.read_bytes() == spoof_bytes, "overwrote unrelated JSON without schema!"

    def task_sym_rep():
        # Existing symlink (even pointing to a valid v1 report) MUST NOT be replaced on POSIX.
        valid_rep = root / "valid_target_rep.json"
        cas = root / "cas_sym_rep"
        _, _ = build("valid_rep_seed", diag=valid_rep, cas_dir=cas, target_path=ro_src, work_dir=root / "w_sym_rep")
        sym_rep = root / "sym_rep.json"
        sym_rep.symlink_to(valid_rep)
        sym_res = subprocess.run(
            [pionc, "build", f"--diag-compile={sym_rep}", "-o", root / "sym_out", single],
            env=dict(env, PION_CACHE_DIR=str(cas)),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert sym_res.returncode != 0
        assert "overlaps" in sym_res.stderr, sym_res.stderr
        assert sym_rep.is_symlink(), "replaced symlink with regular file!"

    def task_bad_keep():
        # Failed build: refusing a non-report target MUST preserve BOTH the file AND the compile error!
        keep_txt = root / "keep_fail.txt"
        keep_txt_bytes = b"do not clobber\n"
        keep_txt.write_bytes(keep_txt_bytes)
        bad_keep = subprocess.run(
            [pionc, "build", f"--diag-compile={keep_txt}", "-o", root / "bad_keep_out", bad_fn],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_bad_keep")),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert bad_keep.returncode != 0
        assert keep_txt.read_bytes() == keep_txt_bytes, "overwrote keep_fail.txt on failed build!"
        assert "missing_fn_r5" in bad_keep.stderr, f"compile error swallowed: {bad_keep.stderr!r}"
        assert "overlaps" in bad_keep.stderr, f"missing overlap diag: {bad_keep.stderr!r}"

    def task_reuse_rep():
        # Failed build reusing a genuine prior v1 report updates it in-place to ok=false and keeps compile error.
        reuse_rep = root / "reuse_rep.json"
        cas = root / "cas_reuse"
        _, reuse_ok = build("reuse_seed", diag=reuse_rep, cas_dir=cas, target_path=ro_src, work_dir=root / "w_reuse")
        assert reuse_ok["ok"] is True
        bad_reuse = subprocess.run(
            [pionc, "build", f"--diag-compile={reuse_rep}", "-o", root / "bad_reuse_out", bad_fn],
            env=dict(env, PION_CACHE_DIR=str(cas)),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert bad_reuse.returncode != 0
        assert "missing_fn_r5" in bad_reuse.stderr, bad_reuse.stderr
        assert json.loads(reuse_rep.read_text(encoding="utf-8"))["ok"] is False

    def task_rt_copy():
        rt_lib_env = os.environ.get("PION_RT_LIB", "")
        if rt_lib_env and Path(rt_lib_env).is_file():
            rt_copy = root / "rt_copy.a"
            rt_bytes = Path(rt_lib_env).read_bytes()
            rt_copy.write_bytes(rt_bytes)
            rt_res = subprocess.run(
                [pionc, "build", f"--diag-compile={rt_copy}", "-o", root / "rt_out", single],
                env=dict(env, PION_CACHE_DIR=str(root / "cas_rt_copy"), PION_RT_LIB=str(rt_copy)),
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            assert rt_res.returncode != 0
            assert "overlaps" in rt_res.stderr, rt_res.stderr
            assert rt_copy.read_bytes() == rt_bytes, "overwrote PION_RT_LIB!"

    def task_absent_toml():
        # Absent reserved input / directory manifest / source paths MUST NOT be created as diag reports.
        absent_toml = ro_src / "pion.toml"
        assert not absent_toml.exists()
        toml_res = subprocess.run(
            [pionc, "build", f"--diag-compile={absent_toml}", "-o", root / "toml_out", ro_src],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_absent_toml")),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert toml_res.returncode != 0
        assert "overlaps" in toml_res.stderr, toml_res.stderr
        assert not absent_toml.exists(), "created pion.toml inside plain source dir!"

    def task_absent_src_pion():
        absent_src_pion = ro_src / "build-report.pion"
        assert not absent_src_pion.exists()
        src_pion_res = subprocess.run(
            [pionc, "build", f"--diag-compile={absent_src_pion}", "-o", root / "src_pion_out", ro_src],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_absent_pion")),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert src_pion_res.returncode != 0
        assert "overlaps" in src_pion_res.stderr, src_pion_res.stderr
        assert not absent_src_pion.exists(), "created *.pion inside plain source dir!"

    def task_missing_src():
        missing_src = root / "missing_r6.pion"
        assert not missing_src.exists()
        miss_res = subprocess.run(
            [pionc, "build", f"--diag-compile={missing_src}", "-o", root / "miss_out", missing_src],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_missing_src")),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert miss_res.returncode != 0
        assert "overlaps" in miss_res.stderr, miss_res.stderr
        assert not missing_src.exists(), "created missing explicit input file!"

    def task_ci_toml():
        # Case-insensitive filesystem reserved-input protection (`PION.TOML`).
        absent_toml_ci = ro_src / "PION.TOML"
        toml_ci_res = subprocess.run(
            [pionc, "build", f"--diag-compile={absent_toml_ci}", "-o", root / "toml_ci_out", ro_src],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_ci_toml")),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert toml_ci_res.returncode != 0
        assert "overlaps" in toml_ci_res.stderr, toml_ci_res.stderr
        assert not absent_toml_ci.exists(), "created PION.TOML on case-insensitive volume!"

    def task_ci_miss():
        # Case-insensitive filesystem reserved-input protection (`Missing_R7.pion` vs `MISSING_R7.PION`).
        miss_a = root / "Missing_R7.pion"
        miss_b = root / "MISSING_R7.PION"
        miss_ci_res = subprocess.run(
            [pionc, "build", f"--diag-compile={miss_b}", "-o", root / "miss_ci_out", miss_a],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_ci_miss")),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert miss_ci_res.returncode != 0
        assert "overlaps" in miss_ci_res.stderr, miss_ci_res.stderr
        assert not miss_a.exists() and not miss_b.exists(), "created case-folded missing input!"

    def task_ci_uni():
        # Unicode case equivalence on case-insensitive volumes (`État` vs `état`).
        uni_a = root / "État_R8.pion"
        uni_b = root / "état_R8.pion"
        uni_res = subprocess.run(
            [pionc, "build", f"--diag-compile={uni_b}", "-o", root / "uni_ci_out", uni_a],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_ci_uni")),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert uni_res.returncode != 0
        assert "overlaps" in uni_res.stderr, uni_res.stderr
        assert not uni_a.exists() and not uni_b.exists(), "created Unicode-equivalent input!"

    def task_darwin_nfd_acl():
        # macOS Unicode NFC/NFD normalization equivalence holds on BOTH case-insensitive AND case-sensitive APFS.
        nfd_a = root / "État_NFD_R9.pion"
        nfd_b = root / "E\u0301tat_NFD_R9.pion"
        nfd_res = subprocess.run(
            [pionc, "build", f"--diag-compile={nfd_b}", "-o", root / "nfd_out", nfd_a],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_darwin_nfd")),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert nfd_res.returncode != 0
        assert "overlaps" in nfd_res.stderr, nfd_res.stderr
        assert not nfd_a.exists() and not nfd_b.exists(), "created NFD-equivalent input on macOS!"

        # Also test ACL directory denying `add_subdirectory` while allowing regular file creation:
        # the uncertain probe MUST skip creating the missing report with a warning rather than clobbering.
        acl_dir = root / "acl_no_subdir"
        acl_dir.mkdir()
        acl_user = os.environ.get("USER", "")
        if acl_user:
            acl_set = subprocess.run(
                ["chmod", "+a", f"{acl_user} deny add_subdirectory", str(acl_dir)],
                capture_output=True,
                check=False,
            )
            if acl_set.returncode == 0:
                try:
                    acl_in = acl_dir / "État_ACL.pion"
                    acl_rep = acl_dir / "E\u0301tat_ACL.pion"
                    acl_res = subprocess.run(
                        [pionc, "build", f"--diag-compile={acl_rep}", "-o", root / "acl_out", acl_in],
                        env=dict(env, PION_CACHE_DIR=str(root / "cas_darwin_acl")),
                        capture_output=True,
                        text=True,
                        encoding="utf-8",
                        check=False,
                    )
                    assert acl_res.returncode != 0
                    assert "warning: could not write compile diagnostics" in acl_res.stderr, acl_res.stderr
                    assert not acl_in.exists() and not acl_rep.exists(), "created report when probe returned -1!"
                finally:
                    subprocess.run(["chmod", "-N", str(acl_dir)], capture_output=True, check=False)

    def task_bs_sib():
        # POSIX sibling directory containing a literal backslash (`ro_src\logs`) MUST NOT be treated as inside `ro_src/`.
        bs_sib = root / "ro_src\\logs"
        bs_sib.mkdir()
        bs_rep = bs_sib / "labels.pion"
        bs_res = subprocess.run(
            [pionc, "build", f"--diag-compile={bs_rep}", "-o", root / "bs_sib_out", ro_src],
            env=dict(env, PION_CACHE_DIR=str(root / "cas_bs_sib")),
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        assert bs_res.returncode == 0, f"sibling dir with literal backslash wrongly rejected: {bs_res.stderr!r}"
        assert json.loads(bs_rep.read_text(encoding="utf-8"))["ok"] is True

    def task_sym_dotdot():
        # POSIX symlink + `..`: out-of-tree `.pion` path reached via an in-tree symlink MUST
        # match the direct out-of-tree path (do not lexically collapse `..` before resolving links).
        sym_assets = root / "sym_assets"
        (sym_assets / "tmp").mkdir(parents=True)
        sym_link = ro_sym_src / "scratch_r8"
        sym_link.symlink_to(sym_assets / "tmp")
        out_tree_direct = sym_assets / "labels.pion"
        out_tree_via_link = ro_sym_src / "scratch_r8" / ".." / "labels.pion"
        sym_env = dict(env, PION_CACHE_DIR=str(root / "cas_sym_dotdot"))
        try:
            for idx, rep_target in enumerate((out_tree_direct, out_tree_via_link)):
                sr = subprocess.run(
                    [pionc, "build", f"--diag-compile={rep_target}", "-o", root / f"sym_dotdot_out_{idx}", ro_sym_src],
                    env=sym_env,
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    check=False,
                )
                assert sr.returncode == 0, f"out-of-tree symlink+.. run {idx} failed: {sr.stderr}"
                assert json.loads(out_tree_direct.read_text(encoding="utf-8"))["ok"] is True
        finally:
            sym_link.unlink()

    def task_fsize():
        # POSIX RLIMIT_FSIZE with default SIGXFSZ disposition: writing a report exceeding RLIMIT_FSIZE
        # MUST NOT kill the successful build with SIGXFSZ, MUST warn, MUST keep the prior report valid,
        # and a subsequent build without the limit MUST succeed and refresh it.
        import resource

        fsize_ssa = root / "fsize_single.ssa"
        fsize_rep = root / "fsize_rep.json"
        fsize_cas = root / "cas_fsize"
        fsize_env = dict(env, PION_CACHE_DIR=str(fsize_cas))
        subprocess.run(
            [pionc, "build", "--emit-ssa", str(fsize_ssa), f"--diag-compile={fsize_rep}", single],
            env=fsize_env,
            check=True,
        )
        prior_bytes = fsize_rep.read_bytes()
        ssa_len = fsize_ssa.stat().st_size
        rep_len = len(prior_bytes)
        if rep_len > ssa_len + 20:
            limit_bytes = (ssa_len + rep_len) // 2
            _, fsize_hard = resource.getrlimit(resource.RLIMIT_FSIZE)

            def set_fsize_limit():
                resource.setrlimit(resource.RLIMIT_FSIZE, (limit_bytes, fsize_hard))

            lim_res = subprocess.run(
                [pionc, "build", "--emit-ssa", str(fsize_ssa), f"--diag-compile={fsize_rep}", single],
                env=fsize_env,
                preexec_fn=set_fsize_limit,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            assert lim_res.returncode == 0, f"RLIMIT_FSIZE killed or failed build: rc={lim_res.returncode} stderr={lim_res.stderr!r}"
            assert "warning: could not write compile diagnostics" in lim_res.stderr, lim_res.stderr
            assert fsize_rep.read_bytes() == prior_bytes, "RLIMIT_FSIZE corrupted prior valid report!"
            rec_res = subprocess.run(
                [pionc, "build", "--emit-ssa", str(fsize_ssa), f"--diag-compile={fsize_rep}", single],
                env=fsize_env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            assert rec_res.returncode == 0, f"post-RLIMIT_FSIZE recovery failed: {rec_res.stderr!r}"
            assert json.loads(fsize_rep.read_text(encoding="utf-8"))["ok"] is True

    def task_long_fname_and_ro():
        # Read-only parent directory (0555) with writable existing report vs non-report file,
        # plus 250-byte filename creation & refresh.
        cas = root / "cas_long_ro"
        long_env = dict(env, PION_CACHE_DIR=str(cas))
        long_fname = root / ("a" * 245 + ".json")
        for idx in range(2):
            lf_res = subprocess.run(
                [pionc, "build", f"--diag-compile={long_fname}", "-o", root / f"lf_out_{idx}", single],
                env=long_env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            assert lf_res.returncode == 0, f"250-byte filename run {idx} failed: {lf_res.stderr}"
            assert json.loads(long_fname.read_text(encoding="utf-8"))["ok"] is True

        if hasattr(os, "geteuid") and os.geteuid() != 0:
            ro_dir = root / "ro_parent"
            ro_dir.mkdir()
            ro_rep = ro_dir / "existing_rep.json"
            _, _ = build("ro_seed", diag=ro_rep, cas_dir=cas, target_path=ro_src, work_dir=root / "w_ro")
            ro_uni_rep = ro_dir / "报告_r10.json"
            _, _ = build("ro_uni_seed", diag=ro_uni_rep, cas_dir=cas, target_path=ro_src, work_dir=root / "w_ro")
            ro_uni_in = ro_dir / "源码_r10.pion"
            ro_uni_in.write_text("pub fn main(w : World) -> Int { 0 }\n", encoding="utf-8")
            ro_other = ro_dir / "existing_other.txt"
            ro_other_bytes = b"not a diag report\n"
            ro_other.write_bytes(ro_other_bytes)
            os.chmod(ro_dir, 0o555)
            try:
                ro_refresh = subprocess.run(
                    [pionc, "build", f"--diag-compile={ro_rep}", "-o", root / "ro_fail_out", bad_fn],
                    env=long_env,
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    check=False,
                )
                assert ro_refresh.returncode != 0
                assert "missing_fn_r5" in ro_refresh.stderr, ro_refresh.stderr
                assert json.loads(ro_rep.read_text(encoding="utf-8"))["ok"] is False

                ro_uni_refresh = subprocess.run(
                    [pionc, "build", f"--diag-compile={ro_uni_rep}", "-o", root / "ro_uni_out", ro_uni_in],
                    env=long_env,
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    check=False,
                )
                assert ro_uni_refresh.returncode == 0, f"existing Unicode report in 0555 dir failed refresh: {ro_uni_refresh.stderr!r}"
                assert json.loads(ro_uni_rep.read_text(encoding="utf-8"))["ok"] is True

                ro_conflict = subprocess.run(
                    [pionc, "build", f"--diag-compile={ro_other}", "-o", root / "ro_conf_out", single],
                    env=long_env,
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    check=False,
                )
                assert ro_conflict.returncode != 0
                assert "overlaps" in ro_conflict.stderr, ro_conflict.stderr
                assert ro_other.read_bytes() == ro_other_bytes
            finally:
                os.chmod(ro_dir, 0o755)

    def task_long_path():
        # Long JSON-escaped directory path (> 512 B, within host PATH_MAX): emitted report MUST
        # cap label fields to <= 512 UTF-8 bytes, stay <= 64 KiB, and succeed on two consecutive runs.
        long_seg = 'a"' * 100
        long_depth = 3 if sys.platform == "darwin" else 6
        long_dir = root
        for d in range(long_depth):
            long_dir = long_dir / f"d{d}_{long_seg}"
        long_dir.mkdir(parents=True)
        (long_dir / "main.pion").write_text("pub fn main(w : World) -> Int { 0 }\n", encoding="utf-8")
        for i in range(6):
            (long_dir / f"u{i}.pion").write_text(f"pub fn u{i}() -> Int {{ {i} }}\n", encoding="utf-8")
        long_rep = root / "long_path_rep.json"
        long_cas = root / "cas_long"
        for run_idx in range(2):
            lr = subprocess.run(
                [pionc, "build", f"--diag-compile={long_rep}", "-o", root / f"long_out_{run_idx}", long_dir],
                env=dict(env, PION_CACHE_DIR=str(long_cas)),
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            assert lr.returncode == 0, f"long-path run {run_idx} failed: {lr.stderr}"
            rep_bytes = long_rep.read_bytes()
            assert len(rep_bytes) <= 65536, f"report exceeded 64 KiB: {len(rep_bytes)}"
            doc = json.loads(rep_bytes.decode("utf-8"))
            assert doc["schema"] == "pionc.diag.compile.v1" and doc["ok"] is True
            if run_idx == 0:
                tail = doc["critical_path"]["tail_unit"]
                assert tail and len(tail.encode("utf-8")) <= 512 and tail.startswith("...") and tail.endswith(".pion"), tail
                assert len(doc["top_units"]) == 5, doc
                for u in doc["top_units"]:
                    assert len(u["unit"].encode("utf-8")) <= 512 and u["unit"].startswith("...") and u["unit"].endswith(".pion"), u

    def task_exit_mode():
        # A one-shot `build` ends with `exit` once everything is done (`drv_cli_fast_exit`):
        # the package's syntax trees and type-check results are left to the process exit.
        # PION_CLI_CLEAN_EXIT=1 keeps the full teardown. Both must link the same bytes, write
        # the same complete report and streams, and leave the CAS in the same state: the
        # over-budget LRU eviction and the end-of-run orphan sweep both ran, and a failed
        # link (after type checking) still exits non-zero with its report.
        def exit_mode_run(mode):
            # One CAS path and one output name for both modes: Apple ld puts the
            # output's name into the ad-hoc code signature (as `build()` notes).
            cas = root / "cas_exit"
            shutil.rmtree(cas, ignore_errors=True)
            (cas / "obj").mkdir(parents=True)
            old_t = 1_000_000_000
            orphan = cas / "obj" / "exit_empty_orphan.o"
            orphan.write_bytes(b"")
            os.utime(orphan, (old_t, old_t))
            old_obj = cas / "obj" / "exit_quota_old.o"
            old_obj.write_bytes(b"Q" * 65536)
            (cas / "index.tsv").write_text("exit_quota_old\t65536\t100\n")
            mode_env = dict(env, PION_CACHE_DIR=str(cas), PION_CACHE_MAX_KB="64")
            if mode == "clean":
                mode_env["PION_CLI_CLEAN_EXIT"] = "1"
            else:
                # Any of these keeps the full teardown: drop them so this run takes the fast exit.
                for var in ("PION_CLI_CLEAN_EXIT", "ASAN_OPTIONS", "LSAN_OPTIONS", "TSAN_OPTIONS"):
                    mode_env.pop(var, None)
            rep = root / f"exit_{mode}.json"
            exe = root / ("exit_built" + exe_ext)
            exe.unlink(missing_ok=True)
            ok = subprocess.run(
                [pionc, "build", f"--diag-compile={rep}", "-o", exe, ro_src],
                env=mode_env,
                capture_output=True,
                check=False,
                timeout=60,
            )
            assert ok.returncode == 0, (mode, ok.stderr)
            linked = normalize_native_bytes(exe.read_bytes())
            doc = json.loads(rep.read_text(encoding="utf-8"))
            assert doc["ok"] is True and doc["cas"]["miss"] == count, (mode, doc)
            assert doc["critical_path"]["link"] is not None, (mode, doc)
            assert not orphan.exists(), f"{mode}: end-of-run sweep kept a stale orphan"
            assert not old_obj.exists(), f"{mode}: over-budget eviction kept the oldest entry"
            rows = sorted(line.split("\t")[0] for line in (cas / "index.tsv").read_text().splitlines() if line)
            assert rows and "exit_quota_old" not in rows, (mode, rows)

            def no_pins(c):
                pins = c / "pins"
                return not (pins.is_dir() and any(".pin" in p.name for p in pins.iterdir()))

            assert no_pins(cas), f"{mode}: pin left behind"
            # A cold CAS, so the link fails after a full type check (the package is kept for the exit).
            bad_cas = root / "cas_exit_fail"
            shutil.rmtree(bad_cas, ignore_errors=True)
            bad_rep = root / f"exit_{mode}_fail.json"
            bad = subprocess.run(
                [pionc, "build", f"--diag-compile={bad_rep}", "-l", "pion_no_such_lib_e2e", "-o", root / f"exit_{mode}_fail", ro_src],
                env=dict(mode_env, PION_CACHE_DIR=str(bad_cas)),
                capture_output=True,
                check=False,
                timeout=60,
            )
            assert bad.returncode != 0 and bad.stderr, (mode, bad.returncode, bad.stderr)
            bad_doc = json.loads(bad_rep.read_text(encoding="utf-8"))
            assert bad_doc["ok"] is False and bad_doc["cas"]["miss"] == count, (mode, bad_doc)
            assert no_pins(bad_cas), f"{mode}: pin left behind after a failed link"
            return linked, ok.stdout, ok.stderr, rows, bad.returncode

        fast = exit_mode_run("fast")
        clean = exit_mode_run("clean")
        assert fast[0] == clean[0], "PION_CLI_CLEAN_EXIT changed the linked bytes"
        assert fast[1:] == clean[1:], (fast[1:], clean[1:])

    with ThreadPoolExecutor(max_workers=max_workers) as pool:
        f_main = submit_task(pool, task_main_chain)
        f_cold_off = submit_task(pool, task_cold_off)
        f_thread_on = submit_task(pool, task_thread_on)
        f_thread_off = submit_task(pool, task_thread_off)
        f_big = [
            submit_task(pool, task_big_one, "big_fork_on", True, False, "fork" if sys.platform != "win32" else "thread"),
            submit_task(pool, task_big_one, "big_fork_off", False, False, None),
            submit_task(pool, task_big_one, "big_thread_on", True, True, "thread"),
            submit_task(pool, task_big_one, "big_thread_off", False, True, None),
        ]
        submit_task(pool, task_ws_vws)
        submit_task(pool, task_exit_mode)
        f_wasm_on = submit_task(pool, task_wasm_on)
        f_wasm_off = submit_task(pool, task_wasm_off)
        submit_task(pool, task_ssa)
        submit_task(pool, task_src_col)
        submit_task(pool, task_broken_dir)
        submit_task(pool, task_web_rt_fail)
        submit_task(pool, task_web_rt_src_col)
        if sys.platform.startswith("linux"):
            submit_task(pool, task_case_linux)
        submit_task(pool, task_spoof_json)
        if sys.platform != "win32":
            submit_task(pool, task_sym_rep)
        submit_task(pool, task_bad_keep)
        submit_task(pool, task_reuse_rep)
        submit_task(pool, task_rt_copy)
        submit_task(pool, task_absent_toml)
        submit_task(pool, task_absent_src_pion)
        submit_task(pool, task_missing_src)
        if fs_case_insensitive:
            submit_task(pool, task_ci_toml)
            submit_task(pool, task_ci_miss)
            submit_task(pool, task_ci_uni)
        if sys.platform == "darwin":
            submit_task(pool, task_darwin_nfd_acl)
        if sys.platform != "win32":
            submit_task(pool, task_bs_sib)
            submit_task(pool, task_sym_dotdot)
            submit_task(pool, task_long_fname_and_ro)
            submit_task(pool, task_long_path)

        # Wait for every submitted future and fail on the first exception.
        for fut in tasks:
            fut.result()

        cold_on_bytes = f_main.result()
        cold_off_bytes = f_cold_off.result()
        assert normalize_native_bytes(cold_on_bytes) == normalize_native_bytes(cold_off_bytes), "cold native output bytes changed under --diag-compile"
        assert normalize_native_bytes(f_thread_on.result()) == normalize_native_bytes(f_thread_off.result()), "threaded output bytes changed under --diag-compile"
        big_bytes = {f.result() for f in f_big}
        assert len(big_bytes) == 1, "fork/thread x diagnostics on/off linked different bytes"
        assert f_wasm_on.result() == f_wasm_off.result()

    # Run after the pool exits so fork()+preexec_fn never executes in a multi-threaded process.
    if sys.platform != "win32":
        task_fsize()

print("diag compile: cold/warm, threaded, ssa/ws scopes, case-sensitivity, closed-world ownership guards, web-rt failure, racy stat, identical native/Wasm, bounded report and fast/clean exit parity PASS")
