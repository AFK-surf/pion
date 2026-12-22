"""Compare independent release builds with different source and output paths."""
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile

pionc = Path(sys.argv[1]).resolve()
hello = Path(__file__).resolve().parents[1] / "benchmarks/pion/hello.pion"


def build(root, suffix, wasm, sign_id=""):
    work = root / suffix
    work.mkdir(exist_ok=True)
    (work / "hello.pion").write_bytes(hello.read_bytes())
    ext = ".wasm" if wasm else (".exe" if os.name == "nt" else "")
    output = work / ("hello_" + suffix + ext)
    args = ["--target", "wasm32", "--no-wasm-opt"] if wasm else []
    if sign_id:
        args.extend(["--sign-id", sign_id])
    env = dict(os.environ, PION_CACHE_DIR=str(work / "cache"))
    if wasm:
        env.update(PION_NO_WASM_OPT="", PION_WASM_OPT=str(work / "missing"))
    subprocess.run([pionc, "build", "--release", *args, "-o", output, work / "hello.pion"],
                   cwd=work, env=env, check=True)
    if not wasm and subprocess.check_output([output]).strip() != b"hello pion":
        sys.exit("bad native output")
    if not wasm and sys.platform == "darwin":
        details = subprocess.check_output(["codesign", "-dv", output], stderr=subprocess.STDOUT)
        expected = "Identifier=" + (sign_id or "pion.bin.hello")
        if expected.encode() not in details.splitlines():
            sys.exit(details)
    digest = hashlib.sha256(output.read_bytes()).hexdigest()
    print(output.name, digest, flush=True)
    return digest


def check_stub(root, suffix, value):
    # Same source and cache, different local header. A relocated key must never
    # validate against the other worktree's dependency manifest.
    pkg = root / suffix / "pkg"
    (pkg / "src").mkdir(parents=True)
    (pkg / "pion.toml").write_text(
        '[package]\nname = "stub"\nversion = "0.1.0"\n[link]\nc_sources = ["stub.c"]\n')
    (pkg / "src/main.pion").write_text(
        'extern "C" fn stub_val() -> Int64\n'
        'fn main(w : World) -> Unit { io_println(w, stub_val().to_string()) }\n')
    (pkg / "local.h").write_text(f"#define VALUE {value}\n")
    (pkg / "stub.c").write_text(
        '#include "local.h"\nlong long stub_val(void) { return sizeof(__FILE__) <= sizeof("./stub.c") ? VALUE : -1; }\n')
    out = subprocess.check_output([pionc, "run", pkg], cwd=pkg,
                                  env=dict(os.environ, PION_CACHE_DIR=str(root / "shared")))
    if out.strip() != str(value).encode():
        sys.exit(f"unexpected stub result: {out!r}")


v = json.loads(subprocess.check_output([pionc, "--version", "--json"]))
if not (v["version"] == "0.1.0" and re.fullmatch(r"(?:[a-f0-9]{40}|[a-f0-9]{64})?", v["git_rev"])
        and re.fullmatch(r"v1:[a-f0-9]{64}:[a-f0-9]{64}", v["compiler_id"])
        and re.fullmatch(r"[a-f0-9]{64}", v["qbe_src_id"])):
    sys.exit(f"invalid compiler identity: {v}")

with tempfile.TemporaryDirectory() as tmp:
    for wasm in (False, True):
        if build(Path(tmp), "a", wasm) != build(Path(tmp), "b", wasm):
            sys.exit("different SHA-256 across worktrees")
    if sys.platform == "darwin":
        root = Path(tmp)
        original = build(root, "a", False)
        build(root, "a", False, "org.example.one")
        build(root, "a", False, "org.example.two")
        if build(root, "a", False) != original:
            sys.exit("different cached signature")
    check_stub(Path(tmp), "a", 1)
    check_stub(Path(tmp), "b", 2)
