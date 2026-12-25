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

def run_batch(args, batch):
    out = []
    cmd_name = args[1]
    inp = "\n".join(job[4] for job in batch) + "\n"
    try:
        r = subprocess.run([pionc] + args + ["--batch"], input=inp.encode("utf-8"), capture_output=True, timeout=60)
    except subprocess.TimeoutExpired:
        return [(job[:4], cmd_name, "timeout") for job in batch]
    if r.returncode not in (0, 1):
        return [(batch[0][:4], cmd_name, "rc=%d %r" % (r.returncode, r.stderr[-160:]))]
    lines = r.stdout.decode("utf-8", "replace").splitlines()
    if len(lines) != len(batch):
        return [(batch[0][:4], cmd_name, "batch lines %d != %d (stderr=%r)" % (len(lines), len(batch), r.stderr[-160:]))]
    any_fail = False
    for job, line in zip(batch, lines):
        try:
            j = json.loads(line)
        except Exception:
            out.append((job[:4], cmd_name, "not json: %r" % line[:160]))
            continue
        if type(j.get("ok")) is not bool:
            out.append((job[:4], cmd_name, "ok %r" % (j.get("ok"),)))
            continue
        if j.get("ok") is False:
            any_fail = True
            if cmd_name == "deps" and j.get("code") not in ("E_DIAG_DEPS_FORMAT", "E_DIAG_DEPS_GATE"):
                out.append((job[:4], cmd_name, "code %r" % j.get("code")))
    if not out and (r.returncode == 1) != any_fail:
        out.append((batch[0][:4], cmd_name, "rc %d != any_fail %r" % (r.returncode, any_fail)))
    return out


def chunk_jobs(items, workers):
    n = max(1, min(workers, len(items)))
    return [items[i::n] for i in range(n)] if items else []


t0 = time.time()
workers = min(4, os.cpu_count() or 1)
batches = []
for b in chunk_jobs(jobs, workers):
    batches.append((["diag", "deps", "--json", "--allow-system", "--max-glibc", "2.28"], b))
exe_jobs = [j for j in jobs if j[0].endswith(".exe")]
for b in chunk_jobs(exe_jobs, workers):
    batches.append((["diag", "native-size", "--json"], b))
with ThreadPoolExecutor(max_workers=workers) as ex:
    bad = [x for res in ex.map(lambda item: run_batch(*item), batches) for x in res]
dt = time.time() - t0
for x in bad[:15]:
    print("BAD", x)
print("[%s] diag mutation test: %d variants in %.1fs, %d failures" % ("PASS" if not bad else "FAIL", len(jobs), dt, len(bad)))
sys.exit(1 if bad else 0)
