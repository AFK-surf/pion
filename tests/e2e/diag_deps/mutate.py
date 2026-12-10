"""Mutation test for `pionc diag deps` / `diag native-size` on untrusted
binaries: the header and table words of valid ELF64, Mach-O 64 and PE32+
samples are set to 0, all ones, top bit only and the file length (just out of
bounds), and each sample is truncated at header boundaries. Each variant must exit 0 or 1 with JSON
that is a result or an error (`diag deps`: E_DIAG_DEPS_FORMAT / _GATE),
never a panic / signal, never a hang.
usage: python3 mutate.py <pionc> <dir with gen_bins.py output>"""
import json, os, struct, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor

pionc, d = sys.argv[1], sys.argv[2]
work = tempfile.mkdtemp()
jobs = []
# (sample, [(start, end, width)]): the header and table words each parser
# trusts; values: 0, all ones, top bit only, the file length (just past the end).
PLAN = {
    "elf_dyn": [(0, 64, 8), (64, 232, 8), (0x2C0, 0x320, 4), (0x340, 0x3B0, 8)],
    "macho": [(0, 136, 4)],
    "bad_macho_sizeofcmds": [(0, 32, 4)],
    "bad_macho_short_dylib": [(0, 40, 4)],
    "bad_pe_opt2.exe": [(0x3C, 0x40, 4), (0x84, 0x9A, 2)],
    "bad_elf_verneednum": [(0x340, 0x3B0, 8)],
    "pe_x64.exe": [(0x3C, 0x40, 4), (0x84, 0x98, 4), (0x98, 0x9C, 2), (0xB0, 0xB8, 8), (0x104, 0x118, 4),
                   (0x188, 0x1D8, 4), (0x600, 0x628, 4), (0x700, 0x708, 4), (0x800, 0x836, 2)],
}
for name, regions in PLAN.items():
    base = open(os.path.join(d, name), "rb").read()
    seen = set()
    for start, end, width in regions:
        for off in range(start, min(end, len(base) - width + 1), width):
            for val in (0, -1, "top", len(base)):
                bits = width * 8
                v = (1 << bits) - 1 if val == -1 else (1 << (bits - 1)) if val == "top" else val & ((1 << bits) - 1)
                b = bytearray(base)
                b[off:off + width] = v.to_bytes(width, "little")
                if bytes(b) == base or (off, width, v) in seen:
                    continue
                seen.add((off, width, v))
                p = os.path.join(work, "%s_%d_%d_%x%s" % (name.split(".")[0], off, width, v, ".exe" if name.endswith(".exe") else ""))
                open(p, "wb").write(b)
                jobs.append((name, off, v, width, p))
    for cut in sorted(set([8, 16, 31, 63, 64, 100, 0x98, 0x188, len(base) // 2, len(base) - 1])):
        if cut < len(base):
            p = os.path.join(work, "%s_cut%d%s" % (name.split(".")[0], cut, ".exe" if name.endswith(".exe") else ""))
            open(p, "wb").write(base[:cut])
            jobs.append((name, cut, "cut", 0, p))

def run(job):
    name, off, val, width, p = job
    out = []
    cmds = [["diag", "deps", "--json", "--allow-system", "--max-glibc", "2.28"]]
    if name.endswith(".exe"):
        # PE support of `native-size` is this command's own reader.
        cmds.append(["diag", "native-size", "--json"])
    for cmd in cmds:
        try:
            r = subprocess.run([pionc] + cmd + [p], capture_output=True, timeout=10)
        except subprocess.TimeoutExpired:
            out.append((job[:4], cmd[1], "timeout"))
            continue
        if r.returncode not in (0, 1):
            out.append((job[:4], cmd[1], "rc=%d %r" % (r.returncode, r.stderr[-160:])))
            continue
        try:
            j = json.loads(r.stdout)
        except Exception:
            out.append((job[:4], cmd[1], "not json: %r" % r.stdout[:160]))
            continue
        if (r.returncode == 1) != (j.get("ok") is False):
            out.append((job[:4], cmd[1], "rc %d with ok %r" % (r.returncode, j.get("ok"))))
        if cmd[1] == "deps" and j.get("ok") is False and j.get("code") not in ("E_DIAG_DEPS_FORMAT", "E_DIAG_DEPS_GATE"):
            out.append((job[:4], cmd[1], "code %r" % j.get("code")))
    return out

t0 = time.time()
with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 1)) as ex:
    bad = [x for res in ex.map(run, jobs) for x in res]
dt = time.time() - t0
for x in bad[:15]:
    print("BAD", x)
print("[%s] diag mutation test: %d variants in %.1fs, %d failures" % ("PASS" if not bad else "FAIL", len(jobs), dt, len(bad)))
sys.exit(1 if bad else 0)
