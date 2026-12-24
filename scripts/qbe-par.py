#!/usr/bin/env python3
"""QBE in parallel, for the bootstrap compilers that nothing ships or compares.

    QBE_PAR_QBE=<qbe> qbe-par.py [qbe options] --obj -o <out.o> <in.ssa>

Takes the command line of qbe, so PION_QBE can point here. Cuts the module at
definition boundaries into one part per CPU (at most 8, or QBE_PAR_JOBS), runs
one qbe per part and joins the objects with `ld -r`. Every definition is compiled from the
same SSA text as in one run; the only change to it is `export`, since the parts
refer to each other's symbols. The object is not the one a single run writes
(symbol visibility, order), so a stage whose binary is kept uses qbe itself.
Any other command line runs qbe unchanged.
"""
import os
import re
import subprocess
import sys

DEF = re.compile(rb'^(?:(?:export|thread|common|section "[^"\n]*"(?: "[^"\n]*")?) )*(?:data|function)\b', re.M)


def main():
    qbe, args = os.environ["QBE_PAR_QBE"], sys.argv[1:]
    jobs = int(os.environ.get("QBE_PAR_JOBS") or min(os.cpu_count() or 1, 8))
    if jobs < 2 or "--obj" not in args or args.count("-o") != 1 or args[-1].startswith("-"):
        os.execv(qbe, [qbe] + args)
    at = args.index("-o")
    out, src, opts = args[at + 1], args[-1], args[:at] + args[at + 2:-1]
    with open(src, "rb") as f:
        text = f.read()
    starts = [m.start() for m in DEF.finditer(text)]
    if len(starts) < 1000:
        os.execv(qbe, [qbe] + args)
    # A part ends at the first definition past its share of the bytes.
    cuts, want = [0], len(text) / jobs
    for s in starts[1:]:
        if len(cuts) < jobs and s >= want * len(cuts):
            cuts.append(s)
    cuts.append(len(text))
    parts, procs = [], []
    try:
        for i, (a, b) in enumerate(zip(cuts, cuts[1:])):
            part = "%s.part%d" % (out, i)
            parts.append(part)
            body = DEF.sub(lambda m: m[0] if m[0].startswith(b"export ") else b"export " + m[0], text[a:b])
            with open(part + ".ssa", "wb") as f:
                f.write(body)
            procs.append(subprocess.Popen([qbe] + opts + ["-o", part + ".o", part + ".ssa"]))
        codes = [p.wait() for p in procs]
        if any(codes):
            sys.exit("qbe-par: qbe failed: %r" % codes)
        subprocess.check_call(["ld", "-r", "-o", out] + [p + ".o" for p in parts])
    finally:
        for p in parts:
            for ext in (".ssa", ".o"):
                if os.path.exists(p + ext):
                    os.unlink(p + ext)


main()
