import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

pionc = Path(sys.argv[1]).resolve()


with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    src = root / "src"
    src.mkdir()
    main = src / "main.pion"
    main.write_text("pub fn main(world : World) -> Int { 0 }\n")
    count = 10
    for i in range(count - 1):
        (src / f"unit{i}.pion").write_text(f"pub fn unit{i}() -> Int {{ {i} }}\n")
    env = dict(os.environ, PION_CACHE_DIR=str(root / "cas"), PION_TEST_STAT_RACY_MS="0")
    env.pop("PION_DIAG_COMPILE", None)

    def build(label, *, diag=None, by_env=False, wasm=False, racy=False, no_fork=False, cas_dir=None, extra_args=(), target_path=None):
        extension = ".wasm" if wasm else (".exe" if sys.platform == "win32" else "")
        dest = root / (label + extension)
        output = root / ("built" + extension)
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
        result = diag.read_text()
        assert len(result.splitlines()) <= 40
        document = json.loads(result)
        assert document["ok"] and document["wall_ms"] >= 0
        assert sum(document["cas"]["miss_reasons"].values()) == document["cas"]["miss"]
        return dest, document

    cold_on, report = build("cold_on", diag=root / "cold.json")
    assert report["cas"]["miss_reasons"] == {"cold": count}, report
    for phase in ["parse", "typecheck", "sig"]:
        assert report["critical_path"][phase] is not None
    assert len(report["top_units"]) == 5, report
    assert report["critical_path"]["tail_unit"], report

    # Independent clean CAS with diagnostics off: cold-on == cold-off on all OSes (incl. Darwin ad-hoc linker sig).
    cold_off, _ = build("cold_off", cas_dir=root / "cas_cold_off")
    assert cold_on.read_bytes() == cold_off.read_bytes(), "cold native output bytes changed under --diag-compile"

    # Warm CAS hits: warm-on == warm-off on all OSes (both copy the cached binary).
    warm_on, report = build("warm_on", diag=root / "warm.json", by_env=True)
    assert report["cas"]["hit"] == count and report["cas"]["miss"] == 0, report
    warm_off, _ = build("warm_off")
    assert warm_on.read_bytes() == warm_off.read_bytes(), "warm native output bytes changed under --diag-compile"
    if sys.platform != "darwin":
        assert cold_on.read_bytes() == warm_on.read_bytes(), "cold vs warm native output bytes changed"

    # Explicit threaded unit path (`PION_NO_FORK_EMIT=1`): must still emit per-unit timings.
    _, thread_report = build("thread_cold", diag=root / "thread.json", no_fork=True, cas_dir=root / "cas_thread")
    assert len(thread_report["top_units"]) == 5, thread_report
    assert thread_report["critical_path"]["tail_unit"], thread_report

    changed = src / "unit0.pion"
    changed.write_text("pub fn unit0() -> Int { 5 }\npub fn added() -> Int { 1 }\n")
    _, report = build("changed", diag=root / "changed.json")
    reasons = report["cas"]["miss_reasons"]
    if sys.platform != "win32":
        assert reasons.get("src_changed") == 1, report
        assert reasons.get("dep_sig_changed") == count - 1, report
    else:
        assert report["cas"]["miss"] == count, report

    changed.touch()
    _, report = build("racy", diag=root / "racy.json", racy=True)
    if sys.platform != "win32":
        assert report["cas"]["racy_stat_reads"] > 0, report
    assert report["cas"]["hit"] == count, report

    # Single-file `--emit-ssa` must report `native_ssa` on both cold miss and warm hit.
    single = root / "single.pion"
    single.write_text("pub fn main(w : World) -> Int { 0 }\n")
    ssa_out = root / "single.ssa"
    _, ssa_cold = build("ssa_cold", diag=root / "ssa_cold.json", cas_dir=root / "cas_ssa", extra_args=("--emit-ssa", str(ssa_out)), target_path=single)
    assert ssa_cold["cas"]["scope"] == "native_ssa" and ssa_cold["cas"]["miss"] == 1, ssa_cold
    _, ssa_warm = build("ssa_warm", diag=root / "ssa_warm.json", cas_dir=root / "cas_ssa", extra_args=("--emit-ssa", str(ssa_out)), target_path=single)
    assert ssa_warm["cas"]["scope"] == "native_ssa" and ssa_warm["cas"]["hit"] == 1, ssa_warm

    # Workspace `--emit-staticlib` must record non-null `workspace_objects`.
    ws_dir = root / "ws_pkg"
    (ws_dir / "src").mkdir(parents=True)
    (ws_dir / "pion.toml").write_text('[package]\nname = "ws_pkg"\nversion = "0.1.0"\n')
    (ws_dir / "src" / "lib.pion").write_text("pub fn answer() -> Int { 42 }\n")
    _, ws_rep = build("ws_lib", diag=root / "ws_lib.json", cas_dir=root / "cas_ws", extra_args=("--emit-staticlib", str(root / "libws.a")), target_path=ws_dir)
    assert ws_rep["critical_path"]["workspace_objects"] is not None, ws_rep

    wasm_on, report = build("wasm_on", diag=root / "wasm.json", wasm=True)
    wasm_off, _ = build("wasm_off", wasm=True)
    assert wasm_on.read_bytes() == wasm_off.read_bytes()
    assert report["critical_path"]["wasm_compile"] is not None
    assert report["critical_path"]["wasm_outline"] is not None

    # Output overlap rejected without clobbering existing binary.
    collision = subprocess.run(
        [pionc, "build", f"--diag-compile={warm_off}", "-o", warm_off, src], env=env, check=False
    )
    assert collision.returncode != 0
    assert warm_off.read_bytes() == warm_on.read_bytes()

    # Directory build: pointing `--diag-compile` at a loaded member source file must NEVER overwrite it
    # on either valid or failing builds.
    main_orig = main.read_bytes()
    src_col = subprocess.run(
        [pionc, "build", f"--diag-compile={main}", "-o", root / "col_out", src], env=env, check=False
    )
    assert src_col.returncode != 0
    assert main.read_bytes() == main_orig, "loaded source file was overwritten by --diag-compile!"

    broken_dir = root / "broken_src"
    broken_dir.mkdir()
    broken_main = broken_dir / "main.pion"
    broken_text = b"pub fn main(w : World) -> Int { syntax error !!! }\n"
    broken_main.write_bytes(broken_text)
    broken_col = subprocess.run(
        [pionc, "build", f"--diag-compile={broken_main}", "-o", root / "broken_out", broken_dir],
        env=env,
        check=False,
    )
    assert broken_col.returncode != 0
    assert broken_main.read_bytes() == broken_text, "failed build overwrote member source file!"

    # `--emit-web-rt` failure after Wasm emit must be reflected as `ok: false` in the report.
    web_rt_fail_diag = root / "web_rt_fail.json"
    bad_web_rt = root / "bad_web_rt.mjs"
    bad_web_rt.write_text("// invalid web rt abi\n")
    web_rt_env = dict(env, PION_WASM_WEB_RT=str(bad_web_rt))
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
            src,
        ],
        env=web_rt_env,
        check=False,
    )
    assert web_rt_fail.returncode != 0
    web_rt_doc = json.loads(web_rt_fail_diag.read_text())
    assert web_rt_doc["ok"] is False, web_rt_doc

print("diag compile: cold/warm, threaded, ssa/ws scopes, source-collision guard, web-rt failure, racy stat, identical native/Wasm and bounded report PASS")
