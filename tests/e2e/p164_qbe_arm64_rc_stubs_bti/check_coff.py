"""P164/P165: the same RC calls in MinGW and SEH assembly and direct COFF."""
import re
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "p124_arm64_win"))
from check_arm64_win import Coff

qbe, target, src, tmp = sys.argv[1:]
arm = target == "arm64_win"
arch = "aarch64" if arm else "x86_64"
machine = 0xAA64 if arm else 0x8664
functions = ("rc_bl", "rc_tailcs", "rc_ftail", "rc_finc", "pion_init_const_rc")


def calls(path, seh):
    obj = Coff(path.read_bytes(), machine)
    result = {}
    for sym in obj.syms:
        if not sym or sym["name"] not in functions:
            continue
        name = sym["name"]
        sec = obj.secs[sym["sec"] - 1]
        assert sec["name"] in (".text", ".text$" + name) and sec["chars"] & 0x1000, sec
        body = obj.body(sec)
        refs = []
        for off, dest, kind in obj.relocs(sec):
            if arm:
                assert kind == 3 and body[off:off+4] == b"\0\0\0\x94", (name, off, kind)
            else:
                assert kind == 4 and body[off-1:off+4] == b"\xe8\0\0\0\0", (name, off, kind)
            refs.append((off, dest["name"]))
        result[name] = body, refs
    assert set(result) == set(functions), result.keys()
    pdata = sum(s["size"] for s in obj.secs if s["name"].split("$")[0] == ".pdata")
    count = Path(src).read_text().count("export function") if seh else 0
    assert pdata == count * (8 if arm else 12), (path, pdata, count)
    return result


for seh in (False, True):
    cmd = [qbe, "-t", target] + (["--seh"] if seh else [])
    asm, direct, assembled = [Path(tmp) / f"rc.{ext}" for ext in ("s", "obj", "asm.obj")]
    subprocess.run(cmd + ["-o", asm, src], check=True)
    subprocess.run(cmd + ["--obj", "-o", direct, src], check=True)
    text = asm.read_text()
    result = calls(direct, seh)
    for name, (_, refs) in result.items():
        block = text.split("\n" + name + ":", 1)[1].split("/* end function", 1)[0]
        names = [dest for _, dest in refs]
        assert re.findall(r"^\s*(?:callq|bl)\s+(pion_rc_\S+)$", block, re.M) == names, block
        if name == "pion_init_const_rc":
            assert names == ["pion_rc_inc", "pion_rc_dec"], names
        elif name in ("rc_bl", "rc_tailcs"):
            saved = r"x(?:19|2[0-8])" if arm else r"r(?:si|di|bx|1[2-5])"
            assert len(names) == 2 and re.fullmatch("pion_rc_dec_" + saved, names[1]), names
            assert names[0].startswith("pion_rc_inc_"), names
        else:
            op = "dec" if name == "rc_ftail" else "inc"
            assert names == [f"pion_rc_{op}_" + ("x1" if arm else "rdx")], names
    if shutil.which("clang"):
        triple = arch + ("-pc-windows-msvc" if seh else "-windows-gnu")
        subprocess.run(["clang", "--target=" + triple, "-c", asm, "-o", assembled], check=True)
        assert calls(assembled, seh) == result, (target, seh, "assembler bytes or relocations differ")
print("[PASS]", target, "RC calls before epilogue, startup moves, COFF bytes and relocations with and without SEH")
