"""Reference for be_reads.pion: `python3 ref.py` prints its line,
`python3 ref.py list` the out-of-range cases (`case idx len m view`)."""
import struct
import sys

M64 = (1 << 64) - 1


def s64(x):
    x &= M64
    return x - (1 << 64) if x >> 63 else x


def s32(x):
    x &= 0xFFFFFFFF
    return x - (1 << 32) if x >> 31 else x


def mix(a, x):
    return s64(a * 1000003 + x)


def filled(n):
    b = bytearray(n)
    s = 12345
    for i in range(n):
        s = s32(s * 1103515245 + 12345)
        b[i] = (s >> 16) & 255
    return b


def rd(b, fmt, i):
    return struct.unpack_from(fmt, b, i)[0]


def all_be(b):
    n, acc = len(b), 0
    for i in range(n):
        if i + 2 <= n:
            acc = mix(acc, rd(b, ">H", i))
            acc = mix(acc, rd(b, ">h", i))
        if i + 4 <= n:
            acc = mix(acc, rd(b, ">I", i))
            acc = mix(acc, rd(b, ">i", i))
            acc = mix(acc, rd(b, ">i", i))
        if i + 8 <= n:
            acc = mix(acc, rd(b, ">q", i))
            acc = mix(acc, rd(b, ">q", i))
            acc = mix(acc, rd(b, ">q", i))
    return acc


def le_be_pairs(b):
    n, acc, i = len(b), 0, 0
    while i + 8 <= n:
        le, be = rd(b, "<Q", i), rd(b, ">Q", i)
        lw, bw = rd(b, "<I", i), rd(b, ">I", i)
        acc = mix(acc, s64(s64(le ^ be) + (lw ^ bw) + s64(le)))
        i += 1
    return acc


def read_one(b, w, m, idx):
    f = {2: [">H", ">h"], 4: [">I", ">i", ">i"], 8: [">q", ">q", ">q"]}[w][m]
    return rd(b, f, idx)


def main():
    big = filled(203)
    big[100], big[101], big[107] = 0xFF, 0xF8, 1
    for k in range(110, 118):
        big[k] = 0xFF
    big[120] = 0x80
    v = big[5:203]
    r = [all_be(big), all_be(v), all_be(v[7:150]), all_be(big), all_be(filled(7)), le_be_pairs(big)]
    case_no = in_r = out_r = macc = 0
    oob = []
    for view in (False, True):
        for ln in (0, 1, 3, 7, 8, 16):
            b = filled(ln + (3 if view else 0))
            bb = b[3:] if view else b
            for w in (2, 4, 8):
                for idx in (-1, -8, -9, -2147483648, 0, ln - w, ln - w + 1, ln, 2147483647):
                    for m in range(2 if w == 2 else 3):
                        if 0 <= idx and idx + w <= ln:
                            macc = mix(macc, read_one(bb, w, m, idx))
                            in_r += 1
                        else:
                            oob.append("%d %d %d %d %d" % (case_no, idx, ln, m, view))
                            out_r += 1
                        case_no += 1
    if len(sys.argv) > 1 and sys.argv[1] == "list":
        print("\n".join(oob))
    else:
        print(" ".join(str(x) for x in r) + " | %d %d %d" % (in_r, out_r, macc))


main()
