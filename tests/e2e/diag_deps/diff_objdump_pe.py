"""Differential test of `pionc diag deps` against GNU `objdump -p` on
structurally mutated PE32+ x64 executables (SPEC.md §6.1).

Each variant rewrites, in place, one field the Windows loader and `objdump`
read: `NumberOfSections`, `SizeOfOptionalHeader`, `NumberOfRvaAndSizes`, the
import / delay-import data directory (RVA, size), a section header field
(`VirtualSize`, `VirtualAddress`, `SizeOfRawData`, `PointerToRawData`), or an
import descriptor (name RVA, a copy over its neighbour, zeroed).

Criterion per variant: `pionc diag deps --json` either fails with
`E_DIAG_DEPS_FORMAT`, or its `needed` list includes every DLL that
`objdump -p` names (case-insensitive).

usage: python3 diff_objdump_pe.py <pionc> <workdir> <seed.exe> ..."""
import json, os, re, shutil, struct, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

pionc, work = sys.argv[1], sys.argv[2]
os.makedirs(work, exist_ok=True)
seeds = [s for s in sys.argv[3:] if os.path.isfile(s)]
objdump = shutil.which("x86_64-w64-mingw32-objdump") or shutil.which("objdump")
if not objdump or not seeds:
    print("[SKIP] diag deps vs objdump (PE): no objdump or no seed")
    sys.exit(0)
probe = subprocess.run([objdump, "-p", seeds[0]], capture_output=True)
if probe.returncode != 0 or b"DLL Name" not in probe.stdout:
    print("[SKIP] diag deps vs objdump (PE): this objdump does not read PE imports")
    sys.exit(0)


def u16(b, o): return struct.unpack_from("<H", b, o)[0]
def u32(b, o): return struct.unpack_from("<I", b, o)[0]


def variants(base):
    pe = u32(base, 0x3C)
    coff = pe + 4
    nsec, opt_size = u16(base, coff + 2), u16(base, coff + 16)
    opt = coff + 20
    dd = opt + 112
    secs = [opt + opt_size + 40 * i for i in range(nsec)]
    out = []
    def mk(tag, off, data):
        if base[off:off + len(data)] != data:
            out.append((tag, [(off, data)]))
    for v in (0, 1, nsec - 1, nsec + 1, 0xFFFF):
        mk("nsec%d" % v, coff + 2, struct.pack("<H", v & 0xFFFF))
    for v in (0, 112, 112 + 8, 112 + 16, opt_size - 8, opt_size + 8):
        mk("optsz%d" % v, coff + 16, struct.pack("<H", v & 0xFFFF))
    for v in (0, 1, 2, 13, 14):
        mk("ndirs%d" % v, opt + 108, struct.pack("<I", v))
    for idx in (1, 13):
        for k, v in enumerate((0, 1, 0x1000, 0x7FFFFFFF, 0xFFFFFFFF)):
            mk("dir%d_rva%d" % (idx, k), dd + 8 * idx, struct.pack("<I", v))
            mk("dir%d_size%d" % (idx, k), dd + 8 * idx + 4, struct.pack("<I", v))
    for i, s in enumerate(secs):
        for field, fo in (("vsize", 8), ("va", 12), ("rawsize", 16), ("rawoff", 20)):
            cur = u32(base, s + fo)
            for v in (0, 1, cur + 0x1000, cur - 1 if cur else 0, 0x7FFFFFFF):
                mk("sec%d_%s_%x" % (i, field, v & 0xFFFFFFFF), s + fo, struct.pack("<I", v & 0xFFFFFFFF))
    # Import descriptors: through the import directory's section.
    irva = u32(base, dd + 8)
    for s in secs:
        va, vsz, rsz, roff = u32(base, s + 12), u32(base, s + 8), u32(base, s + 16), u32(base, s + 20)
        if va <= irva < va + max(vsz, rsz):
            d = roff + irva - va
            n = 0
            while d + 20 <= len(base) and n < 64 and any(base[d:d + 20]):
                for v in (0, 1, 0xFFFFFFFF):
                    mk("imp%d_name%x" % (n, v), d + 12, struct.pack("<I", v))
                mk("imp%d_zero" % n, d, bytes(20))
                if any(base[d + 20:d + 40]):
                    mk("imp%d_over_next" % n, d + 20, base[d:d + 20])
                d += 20
                n += 1
    return out


BASES = {s: open(s, "rb").read() for s in seeds}
jobs = [(s, "orig", []) for s in seeds]
for s in seeds:
    for tag, edits in variants(BASES[s]):
        jobs.append((s, tag, edits))
DLL = re.compile(r"DLL Name: (\S+)")


def run_all():
    paths = []
    for k, (seed, tag, edits) in enumerate(jobs):
        data = bytearray(BASES[seed])
        for off, chunk in edits:
            data[off:off + len(chunk)] = chunk
        p = os.path.join(work, "%d_%s__%s.exe" % (k, os.path.basename(seed), tag))
        with open(p, "wb") as f:
            f.write(data)
        paths.append(p)
    try:
        try:
            r = subprocess.run(
                [pionc, "diag", "deps", "--batch", "--json"],
                input=("\n".join(paths) + "\n").encode("utf-8"),
                capture_output=True,
                timeout=30,
            )
        except subprocess.TimeoutExpired:
            return [("batch", "timeout")]
        if r.returncode not in (0, 1):
            return [("batch", "pionc rc=%d" % r.returncode)]
        lines = r.stdout.decode("utf-8", "replace").splitlines()
        if len(lines) != len(jobs):
            return [("batch", "lines %d != %d" % (len(lines), len(jobs)))]
        bad = []
        to_diff = []
        for (seed, tag, _), p, line in zip(jobs, paths, lines):
            j = json.loads(line)
            if j.get("ok") is False:
                if tag == "orig":
                    bad.append((tag, "a linker-made seed was rejected: %s" % j.get("error")))
                elif j.get("code") != "E_DIAG_DEPS_FORMAT":
                    bad.append((tag, "code %r" % j.get("code")))
                continue
            to_diff.append((seed, tag, p, {n.lower() for n in j["needed"]}))
        def check_ref(item):
            seed, tag, p, have = item
            try:
                ref = subprocess.run([objdump, "-p", p], capture_output=True, timeout=10)
            except subprocess.TimeoutExpired:
                return [(tag, "timeout")]
            return [(os.path.basename(seed), tag, "objdump DLL %s missing from %s" % (n, sorted(have)))
                    for n in DLL.findall(ref.stdout.decode("utf-8", "replace")) if n.lower() not in have]
        if to_diff:
            with ThreadPoolExecutor(max_workers=min(4, os.cpu_count() or 1)) as ex:
                for res in ex.map(check_ref, to_diff):
                    bad.extend(res)
        return bad
    finally:
        for p in paths:
            if os.path.exists(p):
                os.unlink(p)


t0 = time.time()
bad = run_all()
for x in bad[:20]:
    print("BAD", x)
print("[%s] diag deps vs objdump (PE): %d variants of %d seeds in %.1fs, %d failures" % (
    "PASS" if not bad else "FAIL", len(jobs), len(seeds), time.time() - t0, len(bad)))
sys.exit(1 if bad else 0)
