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

    def build(label, *, diag=None, by_env=False, wasm=False, racy=False):
        extension = ".wasm" if wasm else ""
        dest = root / (label + extension)
        output = root / ("built" + extension)
        argv = [pionc, "build", "-o", output]
        call_env = dict(env)
        if racy:
            call_env["PION_TEST_STAT_RACY_MS"] = "600000"
        if wasm:
            argv += ["--target", "wasm32"]
        if diag:
            if by_env:
                call_env["PION_DIAG_COMPILE"] = str(diag)
            else:
                argv.append(f"--diag-compile={diag}")
        subprocess.run([*argv, src], env=call_env, check=True, timeout=30)
        # Darwin ad-hoc signatures depend on the link output basename.
        # Snapshot each result but keep the link destination constant.
        dest.write_bytes(output.read_bytes())
        if diag is None:
            return dest, None
        result = diag.read_text()
        assert len(result.splitlines()) <= 40
        document = json.loads(result)
        assert document["ok"] and document["wall_ms"] >= 0
        assert sum(document["cas"]["miss_reasons"].values()) == document["cas"]["miss"]
        return dest, document

    cold, report = build("cold", diag=root / "cold.json")
    assert report["cas"]["miss_reasons"] == {"cold": count}, report
    for phase in ["parse", "typecheck", "sig"]:
        assert report["critical_path"][phase] is not None
    if report["top_units"]:
        assert len(report["top_units"]) == 5
        assert report["critical_path"]["tail_unit"]
    warm, report = build("warm", diag=root / "warm.json", by_env=True)
    assert report["cas"]["hit"] == count and report["cas"]["miss"] == 0, report
    off, _ = build("off")
    assert cold.read_bytes() == warm.read_bytes() == off.read_bytes(), "native output bytes changed"

    changed = src / "unit0.pion"
    changed.write_text("pub fn unit0() -> Int { 5 }\npub fn added() -> Int { 1 }\n")
    _, report = build("changed", diag=root / "changed.json")
    reasons = report["cas"]["miss_reasons"]
    assert reasons.get("src_changed") == 1, report
    assert reasons.get("dep_sig_changed") == count - 1, report

    changed.touch()
    _, report = build("racy", diag=root / "racy.json", racy=True)
    if sys.platform != "win32":
        assert report["cas"]["racy_stat_reads"] > 0, report
    assert report["cas"]["hit"] == count, report

    wasm_on, report = build("wasm_on", diag=root / "wasm.json", wasm=True)
    wasm_off, _ = build("wasm_off", wasm=True)
    assert wasm_on.read_bytes() == wasm_off.read_bytes()
    assert report["critical_path"]["wasm_compile"] is not None
    assert report["critical_path"]["wasm_outline"] is not None

    collision = subprocess.run(
        [pionc, "build", f"--diag-compile={off}", "-o", off, src], env=env, check=False
    )
    assert collision.returncode != 0
    assert off.read_bytes() == warm.read_bytes()

print("diag compile: cold/warm, CAS repair reasons, racy stat, identical native/Wasm and bounded report PASS")
