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


def build(root, suffix, wasm, sign_id="", source=hello):
    work = root / suffix
    work.mkdir(exist_ok=True)
    (work / "hello.pion").write_bytes(source.read_bytes())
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
        'fn main(w : World) -> Unit { io_println(w, unsafe { stub_val() }.to_string()) }\n')
    (pkg / "local.h").write_text(f"#define VALUE {value}\n")
    (pkg / "stub.c").write_text(
        '#include "local.h"\nlong long stub_val(void) { return sizeof(__FILE__) <= sizeof("./stub.c") ? VALUE : -1; }\n')
    out = subprocess.check_output([pionc, "run", pkg], cwd=pkg,
                                  env=dict(os.environ, PION_CACHE_DIR=str(root / "shared")))
    if out.strip() != str(value).encode():
        sys.exit(f"unexpected stub result: {out!r}")


v = json.loads(subprocess.check_output([pionc, "--version", "--json"]))
if not (v["version"] == "0.4.12" and re.fullmatch(r"(?:[a-f0-9]{40}|[a-f0-9]{64})?", v["git_rev"])
        and re.fullmatch(r"v1:[a-f0-9]{64}:[a-f0-9]{64}", v["compiler_id"])
        and re.fullmatch(r"[a-f0-9]{64}", v["qbe_src_id"])):
    sys.exit(f"invalid compiler identity: {v}")

# A push may publish a merge queue artifact for the exact same commit.
# PR bootstrap compilers keep their revision-independent cache identity.
event = os.getenv("GITHUB_EVENT_NAME")
publish = event == "merge_group" or (event == "push" and os.getenv("GITHUB_REF") == "refs/heads/main")
if (publish or event == "pull_request") and "PION_EMBED_GIT_REV" in os.environ:
    expected = os.environ["GITHUB_SHA"] if publish else ""
    if v["git_rev"] != expected:
        sys.exit(f"{event}: expected git_rev={expected!r}, got {v['git_rev']!r}")

with tempfile.TemporaryDirectory() as tmp:
    for wasm in (False, True):
        if build(Path(tmp), "a", wasm) != build(Path(tmp), "b", wasm):
            sys.exit("different SHA-256 across worktrees")
    # The implicit Wasm reentry panic must not embed the checkout path.
    tls = hello.parents[2] / "tests/e2e/thread_local/cases/reentry_via_fn.pion"
    if build(Path(tmp), "short", True, source=tls) != build(Path(tmp), "longer", True, source=tls):
        sys.exit("different Wasm #thread_local panic locations across worktrees")
    if sys.platform == "darwin":
        root = Path(tmp)
        original = build(root, "a", False)
        build(root, "a", False, "org.example.one")
        build(root, "a", False, "org.example.two")
        if build(root, "a", False) != original:
            sys.exit("different cached signature")
    check_stub(Path(tmp), "a", 1)
    check_stub(Path(tmp), "b", 2)


def check_libraries(root):
    outputs = {}
    failures = []
    for salt in ("one", "different"):
        work = root / salt
        src = work / "pkg/src"
        src.mkdir(parents=True)
        env = dict(os.environ, PION_CACHE_DIR=str(work / "cache"), PION_CACHE_SALT=salt)
        lib = src / "lib.pion"
        lib.write_text('pub extern "C" fn answer() -> Int { 42 }\n')
        toml = src.parent / "pion.toml"
        toml.write_text('[package]\nname = "answer"\nversion = "0.1.0"\n')

        def emit(name, source, install_name=None):
            out = work / name
            flag = "--emit-cdylib" if install_name else "--emit-staticlib"
            subprocess.run([pionc, "build", "--release", flag, out, source],
                           cwd=work, env=env, check=True)
            if install_name:
                actual = subprocess.check_output(["otool", "-D", out]).decode().splitlines()[1]
                print(name, actual)
                if actual != install_name:
                    failures.append(actual)
            digest = hashlib.sha256(out.read_bytes()).hexdigest()
            print(salt, name, digest, flush=True)
            if outputs.setdefault(name, digest) != digest:
                failures.append(name)

        emit("single.a", lib)
        if sys.platform == "darwin":
            emit("libanswer.dylib", lib, "@rpath/libanswer.dylib")
            consumer = work / "consumer.c"
            consumer.write_text("extern int answer(void); int main(void) { return answer() != 42; }\n")
            subprocess.run(["cc", consumer, work / "libanswer.dylib", "-Wl,-rpath,@loader_path",
                            "-o", work / "consumer"], check=True)
            subprocess.run([work / "consumer"], check=True)
            with toml.open("a") as f:
                f.write('[link]\nflags = ["-Wl,-install_name,@rpath/custom.dylib"]\n')
            emit("explicit.dylib", src.parent, "@rpath/custom.dylib")

        dep = work / "dep"
        (dep / "src").mkdir(parents=True)
        (dep / "pion.toml").write_text('[package]\nname = "dep"\nversion = "0.1.0"\n')
        (dep / "src/lib.pion").write_text('pub fn value() -> Int { 42 }\n')
        with toml.open("a") as f:
            f.write('[dependencies]\ndep = { path = "../dep" }\n')
        lib.write_text('import "dep"\npub extern "C" fn answer() -> Int { dep::value() }\n')
        emit("multi.a", src.parent)

    probe = root / "env.pion"
    probe.write_text('fn main(w : World) -> Unit {\n'
                     '  io_println(w, match env_get(w, "PION_NO_PROVENANCE") { Some(v) => v; None => "unset" })\n}\n')
    env.pop("PION_NO_PROVENANCE", None)
    result = subprocess.check_output([pionc, "run", "--no-provenance", probe], env=env).strip()
    if result != b"unset":
        failures.append(f"child inherited PION_NO_PROVENANCE={result!r}")
    if failures:
        sys.exit(f"repro failures: {failures}")


with tempfile.TemporaryDirectory() as tmp:
    check_libraries(Path(tmp))


def check_wasm_publish(root, workspace):
    # Use an identity optimizer so a release build needs the pre-opt digest.
    tool = root / "wasm-opt"
    tool.write_text('#!/bin/sh\nif [ "$1" = --version ]; then echo test; exit; fi\n'
                    'while [ "$2" != -o ]; do shift; done\ncp "$1" "$3"\n')
    tool.chmod(0o755)
    pkg = root / "pkg"
    (pkg / "src").mkdir(parents=True)
    (pkg / "pion.toml").write_text('[package]\nname = "probe"\nversion = "0.1.0"\n')
    source = pkg / "src/main.pion"
    source.write_bytes(hello.read_bytes())
    env = dict(os.environ, PION_CACHE_DIR=str(root / "cache"), PION_WASM_OPT=str(tool),
               PION_NO_WASM_OPT="", PION_CAS_TRACE="1")
    dest = root / "out.wasm"

    def compile_module():
        return subprocess.run([pionc, "build", "--release", "--target", "wasm32",
                               "-o", dest, pkg if workspace else source],
                              env=env, check=True, stderr=subprocess.PIPE).stderr

    compile_module()
    expected = dest.read_bytes()
    module, = (root / "cache/bin").glob("*.wasm")
    sidecar = Path(str(module) + ".rawsha")
    module.unlink()
    sidecar.unlink()
    sidecar.mkdir()  # Force publication of the digest to fail.
    compile_module()
    assert dest.read_bytes() == expected and not module.exists(), (module, workspace)
    sidecar.rmdir()
    compile_module()
    assert sidecar.is_file() and b"[cas-wasm-bin] HIT" in compile_module()


if os.name != "nt":
    for workspace in (False, True):
        with tempfile.TemporaryDirectory() as tmp:
            check_wasm_publish(Path(tmp), workspace)
