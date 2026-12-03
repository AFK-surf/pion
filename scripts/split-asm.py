#!/usr/bin/env python3
"""Split one QBE COFF text file (arm64_win / amd64_win) into N files that
assemble in parallel.

usage: split-asm.py <in.s> <n> <out-prefix>   -> <out-prefix>0.s .. <n-1>.s

QBE puts every function and data object in its own section, so the text
splits at item boundaries (`/* end function */`, `/* end data */`). Items
that were file-local (no `.globl`) are referenced across the pieces, so each
piece declares every symbol it defines `.globl`: the bootstrap seed is one
module with unique names, and each symbol keeps its own one_only COMDAT.
Only the bootstrap scripts use this, to spread the integrated assembler of
LLVM (single-threaded per file) over the runner's cores.
"""
import re
import sys


def main():
    src, n, prefix = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    text = open(src).read()
    items = []
    cur = []
    for ln in text.split("\n"):
        cur.append(ln)
        if ln.startswith("/* end function ") or ln.startswith("/* end data "):
            items.append(cur)
            cur = []
    # trailing lines: the floating-point constant pool (`.Lfp<n>`, local
    # labels every piece may reference): each piece gets its own copy
    tail = cur
    total = sum(sum(len(l) for l in it) for it in items) or 1
    outs = [[] for _ in range(n)]
    acc = 0
    for it in items:
        k = min(n - 1, acc * n // total)
        defs = []
        for l in it:
            m = re.match(r"^([A-Za-z_$][\w.$]*):$", l)
            if m:
                defs.append(m.group(1))
        glob = {l.split()[1] for l in it if l.startswith(".globl ")}
        for d in defs:
            if d not in glob:
                outs[k].append(".globl %s" % d)
        outs[k].extend(it)
        acc += sum(len(l) for l in it)
    for k in range(n):
        outs[k].extend(tail)
    for k in range(n):
        with open("%s%d.s" % (prefix, k), "w") as f:
            f.write("\n".join(outs[k]) + "\n")


if __name__ == "__main__":
    main()
