"""Checks QBE `bswap` encodings in an `objdump -d` listing (GNU or LLVM).

  check_enc.py amd64 <listing> [<listing2>]
      every `bswap` is `[REX] 0F C8+r` with REX.W for 64-bit and REX.B for
      r8-r15; both widths occur, each on a low and on a high (r8-r15)
      register; with a second listing (the assembled text), its bswap
      sequence must be the same.
  check_enc.py arm64 <listing> [<listing2>]
      every `rev` is 0x5ac00800 (w) / 0xdac00c00 (x) | rn << 5 | rd; both
      widths occur; same sequence as listing2 when given.
"""
import re
import sys

LINE = re.compile(r"^\s*[0-9a-f]+:\s+((?:[0-9a-f]{2} )+|[0-9a-f]{8}\s)\s*([a-z][a-z0-9.]*)\s*(.*?)\s*$")
R32 = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"] + ["r%dd" % i for i in range(8, 16)]
R64 = ["rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi"] + ["r%d" % i for i in range(8, 16)]


def die(msg):
    print("FAIL: " + msg)
    sys.exit(1)


def insns(path, want):
    out = []
    for ln in open(path, encoding="utf-8", errors="replace"):
        m = LINE.match(ln)
        if not m:
            continue
        raw, mn, ops = m.group(1).split(), m.group(2), m.group(3)
        if want(mn):
            out.append((raw, mn, ops.split("#")[0].split("//")[0].strip()))
    return out


def amd64(path):
    seen = set()
    seq = []
    for raw, mn, ops in insns(path, lambda mn: mn.startswith("bswap")):
        reg = ops.lstrip("%")
        if reg in R32:
            n, w = R32.index(reg), 0
        elif reg in R64:
            n, w = R64.index(reg), 1
        else:
            die("bswap with operand %r in %s" % (ops, path))
        want = []
        if w or n >= 8:
            want.append(0x40 | (8 if w else 0) | (n >> 3))
        want += [0x0F, 0xC8 + (n & 7)]
        got = [int(b, 16) for b in raw]
        if got != want:
            die("bswap %s encoded %s, want %s" % (ops, " ".join("%02x" % b for b in got), " ".join("%02x" % b for b in want)))
        seen.add((w, n >= 8))
        seq.append(reg)
    for w in (0, 1):
        for hi in (False, True):
            if (w, hi) not in seen:
                die("%s: no %d-bit bswap on a %s register" % (path, 64 if w else 32, "high (r8-r15)" if hi else "low"))
    return seq


def arm64(path):
    seen = set()
    seq = []
    for raw, mn, ops in insns(path, lambda mn: mn == "rev"):
        m = re.match(r"^([wx])(\d+), ?([wx])(\d+)$", ops)
        if not m or m.group(1) != m.group(3):
            die("rev with operands %r in %s" % (ops, path))
        x, d, n = m.group(1) == "x", int(m.group(2)), int(m.group(4))
        word = int(raw[0], 16) if len(raw) == 1 else int("".join(reversed(raw)), 16)
        want = (0xDAC00C00 if x else 0x5AC00800) | (n << 5) | d
        if word != want:
            die("rev %s encoded %08x, want %08x" % (ops, word, want))
        seen.add(x)
        seq.append(ops)
    if seen != {False, True}:
        die("%s: rev of both widths expected, saw %s" % (path, sorted(seen)))
    return seq


def main():
    arch, paths = sys.argv[1], sys.argv[2:]
    f = amd64 if arch == "amd64" else arm64
    seqs = [f(p) for p in paths]
    if len(seqs) == 2 and seqs[0] != seqs[1]:
        die("bswap sequences differ:\n  %s\n  %s" % (seqs[0], seqs[1]))
    print("%s: %d byte swaps, encodings ok%s" % (arch, len(seqs[0]), ", same sequence as the assembled text" if len(seqs) == 2 else ""))


main()
