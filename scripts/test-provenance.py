"""Exercise real cache cutoffs, manifest extraction and section retention."""
import difflib
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

compiler = Path(sys.argv[1]).resolve()
hello = Path(__file__).resolve().parents[1] / "benchmarks/pion/hello.pion"
windows = os.name == "nt"
apple = sys.platform == "darwin"


def run(*args, **kw):
    return subprocess.check_output(args, **kw)


def manifest(path):
    text = run(compiler, "provenance", "--json", "--", path).rstrip(b"\r\n")
    obj = json.loads(text)
    assert obj["schema"] == "pion-prov-v1" and text in path.read_bytes()
    return obj


def tree(path):
    digest = run(compiler, "tree-hash", "--", path).strip().decode()
    assert re.fullmatch("[0-9a-f]{64}", digest)
    return digest


def size(path):
    if apple:
        b = path.read_bytes()
        off = 32
        total = 0
        for _ in range(struct.unpack_from("<I", b, 16)[0]):
            cmd, length = struct.unpack_from("<II", b, off)
            if cmd == 25:
                seg = b[off + 8:off + 24].rstrip(b"\0")
                assert seg != b"__PIONPROV"
                if seg == b"__DATA_CONST":
                    # dyld makes the segment read-only once its fixups are done.
                    assert struct.unpack_from("<I", b, off + 68)[0] & 0x10
                if seg == b"__TEXT":
                    for i in range(struct.unpack_from("<I", b, off + 64)[0]):
                        total += struct.unpack_from("<Q", b, off + 112 + i * 80)[0]
            off += length
        assert total
        return total
    return int(run(shutil.which("size") or "llvm-size", "-B", path).splitlines()[1].split()[0])


def cache_case(root, workspace, wasm):
    pkg = root / ("package" if workspace else "single")
    src = pkg / "src" if workspace else pkg
    src.mkdir(exist_ok=True, parents=True)
    if workspace:
        (pkg / "pion.toml").write_text('[package]\nname = "hello"\nversion = "0.1.0"\n')
    source = src / "hello.pion"
    source.write_bytes(hello.read_bytes())
    dest = root / ("test.wasm" if wasm else "test.exe" if windows else "test")
    flags = ["--target", "wasm32", "--no-wasm-opt"] if wasm else []
    args = [compiler, "build", "--release", *flags, "-o", dest]
    if not workspace:
        args.append(source)
    env = dict(os.environ, PION_CACHE_DIR=str(root / "cache"), PION_CAS_TRACE="1")

    def build(*more):
        proc = subprocess.run([*args, *more], cwd=pkg, env=env, stderr=subprocess.PIPE)
        if proc.returncode:
            sys.exit(proc.stderr.decode(errors="replace"))
        return proc.stderr

    build()
    old = manifest(dest)
    assert old["build"]["sign_id"] is None and old["packages"][0]["tree_sha256"] == tree(pkg)
    assert old["packages"][0]["role"] == "root"
    source.write_bytes(source.read_bytes() + b"\n// comment only\n")
    build()
    trace = build()
    new = manifest(dest)
    assert old["layer1_sha256"] == new["layer1_sha256"]
    assert old["packages"] != new["packages"] and new["packages"][0]["tree_sha256"] == tree(pkg)
    if wasm:
        assert b"[cas-wasm-bin] HIT" in trace, trace
        assert dest.read_bytes().count(b"pion.provenance") == 1
    if apple and not wasm:
        run("codesign", "--verify", dest)
    with_prov = 0 if wasm else size(dest)
    build("--no-provenance")
    assert b"pion-prov-v1" not in dest.read_bytes()
    if wasm:
        assert hashlib.sha256(dest.read_bytes()).hexdigest() == new["layer1_sha256"]
    else:
        baseline = size(dest)
        print(f"hello {new['link']['linker_kind']} text+rodata {baseline} -> {with_prov} B")
        if not windows:
            assert baseline == with_prov
    print(f"provenance workspace={workspace} wasm={wasm} cold/comment/warm/off PASS", flush=True)


def external_link(root, workspace):
    pkg = root / ("archive" if workspace else "loose")
    src = pkg / "src" if workspace else pkg
    src.mkdir(parents=True)
    source = src / "hello.pion"
    source.write_bytes(hello.read_bytes())
    if workspace:
        (pkg / "pion.toml").write_text('[package]\nname = "hello"\nversion = "0.1.0"\n'
                                      '[dependencies]\njson = { std = true }\n')
    rt = Path(os.environ["PION_RT_LIB"]).resolve()
    if not workspace:
        # The external linker can also take the target runtime object directly.
        obj = root / "runtime.o"
        obj.write_bytes(run("ar", "p", rt, "pion_rt.o"))
        rt = obj
    env = dict(os.environ, PION_RT_LIB=str(rt), PION_NO_FAST_LD="1")
    ident = "org.example.hello"
    args = [compiler, "build", pkg if workspace else source, "--release", "--strip"]
    if apple:
        args.extend(["--sign-id", ident])
    previous = None
    for n in ("a", "b"):
        work = pkg.parent / (pkg.name + "-" + n)
        work.mkdir()
        env["PION_CACHE_DIR"] = str(work / "cas")
        lib, prov, exe = work / "lib.a", work / "input.o", work / "hello"
        run(*args, "--emit-staticlib", lib, "--emit-provenance-input", prov, env=env)
        assert b"pion-prov-v1" not in lib.read_bytes() and os.fsencode(root) not in prov.read_bytes()
        if apple:
            flags = ["-Wl,-dead_strip", "-Wl,-final_output," + ident]
            for arg in ("-sectcreate", "__DATA_CONST", "__pion_prov", prov):
                flags.extend(["-Xlinker", arg])
        else:
            flags = [prov, "-Wl,-u,pion_prov_anchor", "-Wl,--gc-sections"]
        run("cc", lib, *flags, rt, "-lm", "-lpthread", "-o", exe)
        run("strip", exe)
        if apple:
            run("codesign", "--remove-signature", exe)
            run("codesign", "--force", "--sign", "-", "--identifier", ident, exe)
            run("codesign", "--verify", exe)
            size(exe)
        assert run(exe).strip() == b"hello pion"
        m = manifest(exe)
        assert m["link"]["rt_sha256"] == hashlib.sha256(rt.read_bytes()).hexdigest()
        assert m["link"]["linker_kind"] == ("ld64" if apple else "bfd")
        if m["target"] not in ("amd64_apple", "rv64"):
            assert re.fullmatch("[0-9a-f]{64}", m["layer1_sha256"])
            if not workspace:
                member = run("ar", "p", lib, "pion0.o")
                if apple:
                    # cctools ar includes newline alignment padding after the Mach-O string table.
                    member = member.rstrip(b"\n")
                frame = b"hello\x000\0" + str(len(member)).encode() + b"\0" + member
                assert hashlib.sha256(frame).hexdigest() == m["layer1_sha256"]
        if workspace:
            assert any(p["role"] == "std" and p["name"] == "json" for p in m["packages"])
        current = [p.read_bytes() for p in (lib, prov, exe)]
        assert previous is None or previous == current
        previous = current
    print(f"external link workspace={workspace} deterministic archive, input and stripped executable PASS")


def invalid_outputs(root):
    lib = ["--emit-staticlib", root / "lib.a"]
    emit = ["--emit-provenance-input", root / "input.o"]
    for args in (emit, [*lib, emit[0]], [*lib, *emit, *emit], [*lib, emit[0], lib[1]],
                 [*lib, *emit, "--no-provenance"], [*lib, *emit, "-o", root / "exe"],
                 [*lib, *emit, "--emit-cdylib", root / "lib.so"], [*lib, *emit, "--target", "wasm32"],
                 [*lib, *emit, "--emit-obj", root / "out.o"]):
        p = subprocess.run([compiler, "build", hello, *args], stderr=subprocess.PIPE)
        assert p.returncode and b"--emit-provenance-input" in p.stderr, (args, p.stderr)
    assert not lib[1].exists() and not emit[1].exists()


def check_tree(root):
    pkg = root / "inputs"
    pkg.mkdir()
    (pkg / "asset").write_bytes(b"123")
    (pkg / "m.pion").write_text('let DATA : ImmBytes = include_bytes("asset")\n')
    before = tree(pkg)
    (pkg / "asset").write_bytes(b"456")
    assert before != tree(pkg)
    toml = pkg / "pion.toml"
    package = b'[package]\nname = "inputs"\nversion = "0.1.0"\n'
    resources = b'[link.windows]\nrc_sources = ["app.rc"]\n'
    toml.write_bytes(package + resources)
    for name in ("app.rc", "local.h", "local.hpp", "local.hh", "local.hxx", "local.inc"):
        source = pkg / name
        source.write_bytes(b"/* before */")
        before = tree(pkg)
        source.write_bytes(b"/* after */")
        assert tree(pkg) != before, name
    toml.write_bytes(package + b'[link]\nc_sources = ["stub.c", "stub.cpp"]\n' + resources +
                     b'[link.test]\nc_sources = ["test.c", "test.cpp"]\nrc_sources = ["test.rc"]\n')
    stub = pkg / "stub.c"
    stub.write_bytes(b"int answer(void) { return 42; }\n")
    before = tree(pkg)
    for name in ("test.c", "test.cpp", "test.rc"):
        (pkg / name).write_bytes(b"/* test-only */")
        assert tree(pkg) == before, name
    stub.write_bytes(b"int answer(void) { return 43; }\n")
    assert tree(pkg) != before
    cpp = pkg / "stub.cpp"
    cpp.write_bytes(b"int value = 1;\n")
    before = tree(pkg)
    cpp.write_bytes(b"int value = 2;\n")
    assert tree(pkg) != before
    print("Production C/C++, resources, headers and test-only exclusions PASS")
    # The 1 MiB limit applies to the encoded manifest, not source files.
    large = b"/*" + b"x" * (1 << 20) + b"*/"
    stub.write_bytes(large)
    before = tree(pkg)
    stub.write_bytes(large + b"\n")
    assert tree(pkg) != before
    if windows:
        return

    def frame(name, data):
        return name + b"\0" + str(len(data)).encode() + b"\0" + data

    links = root / "links"
    links.mkdir()
    (links / "loop").symlink_to(links, target_is_directory=True)
    assert tree(links) == hashlib.sha256(b"").hexdigest()
    alias = links / "alias.pion"
    target = links / "data"
    alias.symlink_to(target)
    for data in (b"abc", b"def"):
        target.write_bytes(data)
        assert tree(links) == hashlib.sha256(frame(b"alias.pion", data)).hexdigest()
    alias.unlink()
    before = tree(links)
    outside = root / "outside"
    alias.symlink_to(outside)
    assert subprocess.call([compiler, "tree-hash", "--", links], stderr=subprocess.DEVNULL) != 0
    marker = frame(b"external-link\0alias.pion", b"")
    for data in (b"abc", b'let S : String = include_str("missing")\n'):
        outside.write_bytes(data)
        assert tree(links) == hashlib.sha256(marker).hexdigest() != before
    alias.unlink()
    assert tree(links) == before
    (links / "pion.toml").symlink_to(outside)
    assert tree(links) == hashlib.sha256(frame(b"external-link\0pion.toml", b"")).hexdigest()
    outside.write_bytes(b'[package]\nname = "links"\nversion = "0.1.0"\n')
    (links / "main.pion").write_bytes(hello.read_bytes())
    exe = root / "linked"
    run(compiler, "build", "-o", exe, cwd=links)
    assert manifest(exe)["packages"][0]["tree_sha256"] == tree(links)
    outside.write_bytes(outside.read_bytes() + b"[build]\nprovenance = false\n")
    run(compiler, "build", "-o", exe, cwd=links)
    assert b"pion-prov-v1" not in exe.read_bytes()
    print("C inputs, file and directory symlinks, external manifest and build.provenance PASS")


def capture_object(root, cc):
    # Record the actual object the driver passes to CC. The final link
    # still goes through the system toolchain, with its normal flags.
    wrapper = root / "record.py"
    wrapper.write_text("""
import os, shutil, subprocess, sys
from pathlib import Path
for arg in sys.argv[1:]:
    if arg.endswith(".o") and Path(arg).is_file() and b"pion_prov_anchor" in Path(arg).read_bytes():
        shutil.copyfile(arg, "prov.o")
sys.exit(subprocess.call([os.environ["REAL_CC"], *sys.argv[1:]]))
""")
    env = dict(os.environ, CC=("python.exe" if windows else "python3") + " record.py", REAL_CC=cc, PION_WIN_ABI="mingw",
               PION_CACHE_DIR=str(root / "capture"), PION_NO_FAST_LD="1", PION_NO_ELF_LINK="1")
    exe = root / ("sample.exe" if windows else "sample")
    run(compiler, "build", "--release", "-o", exe, hello, cwd=root, env=env)
    obj = root / "prov.o"
    assert manifest(exe) == manifest(obj)
    if windows:
        external = root / "external.obj"
        run(compiler, "build", "--release", "--emit-staticlib", root / "sample.a",
            "--emit-provenance-input", external, hello, cwd=root, env=env)
        assert external.read_bytes() == obj.read_bytes()
    return obj


def stack_flags(exe):
    lines = run("readelf", "-lW", exe).splitlines()
    flags, = [line.split()[-2] for line in lines if b"GNU_STACK" in line]
    return flags.decode()


def linux_links(root, obj, cc):
    c = root / "tiny.c"
    c.write_text("int main(void) { return 0; }\n")
    tiny = root / "tiny.o"
    run(cc, "-fPIC", "-c", c, "-o", tiny)
    headers = run("readelf", "-SW", obj)
    assert re.search(rb"\.note\.GNU-stack\s+PROGBITS\s+0+\s+[a-f0-9]+\s+0+\s+00\s+0\s+0\s+1", headers)
    for linker in ("bfd", "lld", "mold"):
        if linker != "bfd" and not shutil.which("ld." + linker):
            print(f"ld.{linker} not installed")
            continue
        base = [cc, "-fuse-ld=" + linker, "-Wl,--gc-sections", tiny]
        args = [*base, obj, "-Wl,-u,pion_prov_anchor"]
        exe, so = root / "tiny", root / "tiny.so"
        run(*base, "-o", exe)
        before = size(exe)
        stack = stack_flags(exe)
        sections = run("readelf", "-SW", exe).decode().splitlines()
        properties = run("readelf", "-n", exe).splitlines()
        link = subprocess.run([*args, "-o", exe], stderr=subprocess.PIPE, check=True)
        assert b"missing .note.GNU-stack" not in link.stderr, link.stderr
        run(exe)
        after = size(exe)
        print(f"ELF {linker}: size -B text {before} -> {after} B, GNU_STACK {stack} -> {stack_flags(exe)}", flush=True)
        if before != after:
            actual = run("readelf", "-SW", exe).decode().splitlines()
            print("\n".join(difflib.unified_diff(sections, actual, "plain", "with manifest")))
        assert before == after
        assert stack_flags(exe) == stack == "RW"
        for line in properties:
            if b"feature:" in line:
                assert line in run("readelf", "-n", exe).splitlines(), line
        expected = run(compiler, "provenance", "--json", "--", obj)
        run(*args, "-shared", "-o", so)
        assert b"pion_prov_anchor" not in run("nm", "-D", so)
        for binary in (exe, so):
            for strip in (False, True):
                if strip:
                    run("strip", binary)
                assert run(compiler, "provenance", "--json", "--", binary) == expected
        print(f"ELF {linker}: strip and hidden anchor PASS")


def pe_section(path, payload):
    data = path.read_bytes()
    pe = struct.unpack_from("<I", data, 60)[0]
    n = struct.unpack_from("<H", data, pe + 6)[0]
    start = pe + 24 + struct.unpack_from("<H", data, pe + 20)[0]
    headers = [start + i * 40 for i in range(n)]
    h, = [h for h in headers if data[h:h+8] == b".pionprv"]
    length, _, raw, pos = struct.unpack_from("<IIII", data, h + 8)
    bits = struct.unpack_from("<I", data, h + 36)[0]
    assert not bits & 0xa0001a00 and length <= raw
    assert data[pos:pos+raw].rstrip(b"\0") == payload
    return bits


def windows_links(root, obj, cc):
    # The Python interpreter may be x64 even on an ARM64 runner. Use the
    # same compiler as the DLL for the loader and export-table check.
    loader = root / "loader.exe"
    source = root / "loader.c"
    source.write_text("""
#include <windows.h>
int main(int argc, char **argv) {
    HMODULE h = argc == 2 ? LoadLibraryA(argv[1]) : NULL;
    if (!h) return 1;
    int exported = GetProcAddress(h, "pion_prov_anchor") != NULL;
    FreeLibrary(h);
    return exported;
}
""")
    run(cc, source, "-o", loader)
    original = obj.read_bytes()
    length, start = struct.unpack_from("<II", original, 36)
    payload = original[start:start+length]
    assert original[60:68] == b".drectve" and start == 100
    assert struct.unpack_from("<I", original, 96)[0] == 0x00100a00
    assert struct.unpack_from("<I", original, 56)[0] == 0x40000040
    directive = b" -exclude-symbols:pion_prov_anchor"
    assert original[start+length:].startswith(directive)
    # Restore the one-section form emitted for the MSVC ABI.
    msvc = bytearray(original[:60] + payload + original[start+length+len(directive):])
    struct.pack_into("<H", msvc, 2, 1)
    struct.pack_into("<I", msvc, 8, 60 + length)
    struct.pack_into("<I", msvc, 40, 60)
    anchor = "pion_prov_anchor"
    lld = shutil.which("lld-link")
    if not lld:
        candidates = list(Path(os.environ["ProgramFiles"]).glob("LLVM*/bin/lld-link.exe"))
        lld = candidates[0] if candidates else None
    assert lld, "lld-link needed for /OPT:REF"
    for flags in (0x40000040, 0x40):
        for mode in ("mingw", "lld-link"):
            data = original if mode == "mingw" else msvc
            obj.write_bytes(data[:56] + struct.pack("<I", flags) + data[60:])
            dll = root / f"{mode}-{flags}.dll"
            if mode == "mingw":
                run(cc, "-shared", "-Wl,--gc-sections", "-Wl,-u," + anchor, obj, "-o", dll)
            else:
                run(lld, "/DLL", "/NOENTRY", "/OPT:REF", "/INCLUDE:" + anchor, "/OUT:" + str(dll), obj)
            bits = pe_section(dll, payload)
            run(loader, dll)
            before = size(dll)
            run(shutil.which("strip") or "llvm-strip", dll)
            assert pe_section(dll, payload) == bits
            run(loader, dll)
            print(f"PE {mode} input={flags:#010x} output={bits:#010x} size -B text={before} B, load/strip/no export PASS")


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    for ws in (False, True):
        for wasm in (False, True):
            cache_case(root, ws, wasm)
    check_tree(root)
    invalid_outputs(root)
    if not windows:
        for ws in (False, True):
            external_link(root, ws)
    if not apple:
        cc = os.getenv("CC") or ("gcc" if windows else "cc")
        obj = capture_object(root, cc)
        (windows_links if windows else linux_links)(root, obj, cc)
