"""Exercise the driver's binary readers on any host, without an Apple SDK."""
from pathlib import Path
from struct import pack
import re
import subprocess
import sys
import tempfile


def obj(version, platform=1):
    cmd = (pack("<4I", 36, 16, version, 0) if platform is None else
           pack("<6I", 50, 24, platform, version, 0, 0))
    return pack("<8I", 0xfeedfacf, 0x100000c, 0, 1, 1, len(cmd), 0, 0) + cmd


def member(name, data):
    payload = name + data
    header = f"#1/{len(name):<13}{0:<12}{0:<6}{0:<6}{644:<8}{len(payload):<10}`\n"
    return header.encode() + payload + b"\n" * (len(payload) % 2)


# Compile the actual private helpers with a small test main. No test API in pionc.
cli = Path(__file__).resolve().parents[3] / "compiler/src/cli"
source = "\n".join((cli / f).read_text() for f in
                   ("main.pion", "native_link.pion", "diag_deps.pion"))
helpers = """
drv_rt_lib_u32_le drv_rt_lib_parse_dec drv_ar_name_is drv_ar_magic
drv_ar_symdef_width drv_ar_member drv_parse_macos_minos_packed
drv_format_macos_minos_packed dd_macho_version drv_minos_gt
drv_rt_lib_obj_macos_minos drv_rt_lib_max_macos_minos
""".split()
code = [re.search(r"^fn " + name + r"\(.*?^}", source, re.M | re.S)[0] for name in helpers]
code.append("pub fn main(world : World) -> Int {")
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    low, high = obj(12 << 16), obj(0x1b0200)
    mixed = (b"!<arch>\n" + member(b"__.SYMDEF", obj(0x200000)) +
             member(b"one.o", low) + member(b"two.o", high))
    for name, data, want in [
        ("low", low, "12.0"), ("high", high, "27.2"), ("mixed", mixed, "27.2"),
        ("patch", obj(0xd0501), "13.5.1"), ("old", obj(0xa0f00, None), "10.15"),
        ("ios", obj(0x1b0200, 2), "0.0"), ("sim", obj(0x1b0200, 7), "0.0"),
        ("elf", b"\x7fELF" + high[4:], "0.0"), ("short", high[:-1], "0.0"),
        ("bad", high[:36] + pack("<I", 0xffffffff) + high[40:], "0.0"),
    ]:
        (root / name).write_bytes(data)
        code.append(f'  let v_{name} = drv_rt_lib_max_macos_minos(world, "{name}")')
        code.append(f'  if drv_format_macos_minos_packed(v_{name}) != "{want}" || '
                    f'v_{name} != drv_parse_macos_minos_packed("{want}") {{ return 1 }}')
    for hi, lo in [("12.0", "9.0"), ("13.5.2", "13.5.1"), ("27.2", "12.0")]:
        code.append(f'  if !drv_minos_gt(drv_parse_macos_minos_packed("{hi}"), '
                    f'drv_parse_macos_minos_packed("{lo}")) {{ return 2 }}')
    for bad in ("12.", "1..2", "1.2.3.4", "65536", "2.256", "12a"):
        code.append(f'  if drv_parse_macos_minos_packed("{bad}") != 0 {{ return 3 }}')
    code.append("  0\n}")
    (root / "probe.pion").write_text("\n\n".join(code))
    subprocess.run([sys.argv[1], "run", "probe.pion"], cwd=root, check=True)
print("PASS: macOS deployment versions, Mach-O objects and mixed BSD archive")
