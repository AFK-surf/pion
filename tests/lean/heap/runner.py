#!/usr/bin/env python3
"""runner.py <pionc> <work> <lean.out> <package>..: runs every `pub fn c_*` of the packages natively,
each in a process of its own, and compares the results with those `HeapCases.lean` printed. `c_dev_*` runs in a dev build, the others
in a release build. `c_*_gives_7` says what is right, for what both could have wrong."""
import difflib
import platform
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

pionc, work, lean_out = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
cases, deps, arms, imports = [], [], [], []
for pkg in map(Path, sys.argv[4:]):
    name = re.search(r'^name = "([^"]+)"', (pkg / "pion.toml").read_text(), re.M)[1].split("/")[-1]
    imports.append(f'import "{name}" as {name}')
    deps.append(f'{name} = {{ path = "{pkg.resolve()}" }}')
    for case, world in re.findall(r"^pub fn c_(\w+)\((world)?", (pkg / "src/lib.pion").read_text(), re.M):
        cases.append(f"{name}.{case}")
        arms.append(f'    "{name}.{case}" => {name}::c_{case}({world}).to_string()')
main = work / "native"
(main / "src").mkdir(parents=True, exist_ok=True)
(main / "pion.toml").write_text('[package]\nname = "native"\nversion = "0.1.0"\n\n[dependencies]\n' + "\n".join(deps) + "\n")
(main / "src/main.pion").write_text(
    "\n".join(imports) + "\n\npub fn main(world : World) -> Int {\n  let name = args_get(world)[1]\n"
    "  let r = match name {\n" + "\n".join(arms) + '\n    _ => panic("no such case")\n  }\n'
    '  io_println(world, "\\{name}: OK \\{r}")\n  0\n}\n')
exes = [work / "native.exe", work / "native-dev.exe"]
for exe, opts in zip(exes, (["--release"], [])):
    r = subprocess.run([pionc, "build", *opts, "-o", exe, main], capture_output=True, text=True)
    if r.returncode:
        sys.exit(r.stdout + r.stderr)


def run(case):
    p = subprocess.run([exes[".dev_" in case], case], capture_output=True, timeout=60)
    if p.returncode == 0:
        return p.stdout.decode().rstrip("\n")
    if p.returncode in (134, -6):
        # `c_panic_*` says what it panics with, one character for each byte
        msg = re.search(rb"^pion panic at [^\n]*?:\d+: (.*)$", p.stderr, re.M)[1].decode("latin-1") if ".panic_" in case else ""
        return f"{case}: TRAP {msg}".rstrip()
    if p.returncode == -8:  # a division that x86-64 traps and ARM64 gives a value
        return f"{case}: DIVISION"
    sys.exit(f"{case} exited with {p.returncode}: {p.stderr.decode()}")


with ThreadPoolExecutor() as pool:
    native = list(pool.map(run, cases))
lean = [re.sub(r"STUCK .*\.(divByZero|divOverflow)$", "DIVISION", x) for x in lean_out.read_text("utf-8").split("\n")[:-1]]
lean = [x if ".panic_" in x.split(":")[0] else re.sub(r": TRAP .*", ": TRAP", x) for x in lean]
for x in native:
    if (m := re.match(r"\S+_gives_(\w+): (.*)", x)) and m[2] != f"OK {m[1]}":
        sys.exit(f"native gives a wrong result: {x}")
skipped = 0
if platform.machine() in ("arm64", "aarch64"):  # nothing to compare where the result is not defined
    pairs = [(x, y) for x, y in zip(native, lean, strict=True) if not y.endswith(": DIVISION")]
    skipped = len(lean) - len(pairs)
    native, lean = [x for x, _ in pairs], [y for _, y in pairs]
if native != lean:
    sys.exit("\n".join(difflib.unified_diff(native, lean, "native", "lean", lineterm="")))
print(f"heap semantics: {len(native)} cases, native and Lean equal "
      f"({sum(': TRAP' in x for x in native)} traps, {sum(x.endswith(': DIVISION') for x in native)} undefined divisions), {skipped} skipped")
