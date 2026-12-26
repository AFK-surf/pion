"""Writes gzip_cases.bin and gzip_cases.txt, the cases gunzip_test.pion
decodes with std/fetch's gzip decoder. Each case says where it comes from:
`zlib` (made by the system zlib's compressor: levels 0, 1, 6 and 9, every
strategy, small and large windows and memory), `hand` (built here bit by bit: headers
with every optional field, fixed-Huffman streams with distance 32,768,
dynamic blocks with incomplete codes) or `mutated` (a zlib stream cut,
flipped or padded). Every case but one is checked against the system zlib here
(`zlib.decompress(stream, 31)` must give the same bytes, or must fail), so a
regenerated file that no longer tests what it says fails at once. One
exception: `empty-body`, an empty body, which is not a gzip stream and is
handed over empty.

gzip_cases.txt has one line per case: `NAME OFFSET LENGTH SOURCE ok RAWLEN
FNV1A64` (the decoded length and the FNV-1a 64 hash of the decoded bytes, in
hex without leading zeros), `NAME OFFSET LENGTH SOURCE bad REASON` (a word
the error message must contain) or `NAME OFFSET LENGTH SOURCE big RAWLEN`
(decoded size, for the limit test). OFFSET / LENGTH locate the stream in
gzip_cases.bin.

Run with `python3 -I gen_gzip_cases.py` from this directory; the output is
deterministic (fixed seed, mtime 0).
"""
import gzip, random, struct, zlib

rnd = random.Random(7)
WORDS = "the quick brown fox jumps over lazy dog pion fetch gzip stream window block huffman code".split()


def text(n):
    s = []
    while sum(map(len, s)) < n:
        s.append(" ".join(rnd.choice(WORDS) for _ in range(rnd.randint(3, 12))) + "\n")
    return "".join(s).encode()[:n]


def noise(n):
    return bytes(rnd.getrandbits(8) for _ in range(n))


def fix_os(member):
    """`member` with its header's OS byte set to 255 (unknown): zlib writes
    the platform it runs on (3 Unix, 19 macOS), and the files must come out
    the same everywhere."""
    assert member[3] & 2 == 0  # (no FHCRC to recompute)
    return member[:9] + b"\xff" + member[10:]


def gz(data, level=6, strategy=zlib.Z_DEFAULT_STRATEGY, memlevel=8, wbits=15):
    c = zlib.compressobj(level, zlib.DEFLATED, wbits + 16, memlevel, strategy)
    return fix_os(c.compress(data) + c.flush())


def gzc(data):
    """`gzip.compress` at level 9 (its default until Python 3.15, named
    so every Python gives the same bytes), mtime 0, the OS byte fixed (one
    member)."""
    return fix_os(gzip.compress(data, compresslevel=9, mtime=0))


def fnv(b):
    h = 0xCBF29CE484222325
    for x in b:
        h = ((h ^ x) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return "%x" % h


blob = bytearray()
lines = []


def zlib_gunzip(stream):
    """The system zlib's decoding of every member of `stream`."""
    out, rest = b"", stream
    while True:
        d = zlib.decompressobj(31)
        out += d.decompress(rest) + d.flush()
        if not d.eof:
            raise zlib.error("truncated")
        rest = d.unused_data
        if not rest:
            return out


def add(name, stream, src, kind, extra):
    lines.append("%s %d %d %s %s %s" % (name, len(blob), len(stream), src, kind, extra))
    blob.extend(stream)


def ok(name, raw, stream, src="zlib"):
    assert zlib_gunzip(stream) == raw, name + ": zlib decodes it differently"
    add(name, stream, src, "ok", "%d %s" % (len(raw), fnv(raw)))


def bad(name, stream, reason, src="mutated"):
    try:
        zlib_gunzip(stream)
    except zlib.error:
        pass
    else:
        raise AssertionError(name + ": zlib accepts it")
    add(name, stream, src, "bad", reason)


inputs = {"text": text(6000), "noise": noise(2000), "zeros": bytes(8000), "empty": b"", "one": b"x"}
strategies = {"default": zlib.Z_DEFAULT_STRATEGY, "filtered": zlib.Z_FILTERED, "huffman": zlib.Z_HUFFMAN_ONLY,
              "rle": zlib.Z_RLE, "fixed": zlib.Z_FIXED}
for iname, raw in inputs.items():
    ok(iname + "-l0", raw, gz(raw, 0))
    for lvl in (1, 6, 9):
        for sname, st in strategies.items():
            ok("%s-l%d-%s" % (iname, lvl, sname), raw, gz(raw, lvl, st))
    ok(iname + "-gzipmod", raw, gzc(raw))
    # memLevel 1: many small blocks, references across block boundaries
    ok(iname + "-mem1", raw, gz(raw, 9, memlevel=1))
    ok(iname + "-w9", raw, gz(raw, 9, wbits=9))
# a stored block, then Huffman blocks, in one stream
mix = noise(1500) + text(5000) + noise(1500)
ok("stored-and-huffman", mix, gz(mix, 6))
ok("stored-and-fixed", mix, gz(mix, 6, zlib.Z_FIXED))
t1, t2 = text(1000), noise(500)
ok("two-members", t1 + t2, gzc(t1) + gzc(t2))
ok("member-then-empty-member", t1, gzc(t1) + gzc(b""))

# hand-made headers: every optional field, long ones too
body = text(3000)
deflated = zlib.compressobj(6, zlib.DEFLATED, -15)
raw_deflate = deflated.compress(body) + deflated.flush()
trailer = struct.pack("<II", zlib.crc32(body) & 0xFFFFFFFF, len(body) & 0xFFFFFFFF)


def member(flags, fields):
    head = bytes([31, 139, 8, flags, 0, 0, 0, 0, 0, 255]) + fields
    return head + raw_deflate + trailer


extra = b"AB" + struct.pack("<H", 4) + b"data"
ok("hdr-fextra", body, member(4, struct.pack("<H", len(extra)) + extra), "hand")
ok("hdr-fname", body, member(8, b"report.json\x00"), "hand")
ok("hdr-fcomment", body, member(16, b"made by hand\x00"), "hand")
hdr = bytes([31, 139, 8, 2 | 4 | 8 | 16, 0, 0, 0, 0, 0, 255]) + struct.pack("<H", len(extra)) + extra + b"n\x00c\x00"
ok("hdr-all-fields", body, hdr + struct.pack("<H", zlib.crc32(hdr) & 0xFFFF) + raw_deflate + trailer, "hand")
hdr2 = bytes([31, 139, 8, 2, 0, 0, 0, 0, 0, 255])
ok("hdr-fhcrc", body, hdr2 + struct.pack("<H", zlib.crc32(hdr2) & 0xFFFF) + raw_deflate + trailer, "hand")
bad("hdr-fhcrc-wrong", hdr2 + struct.pack("<H", (zlib.crc32(hdr2) ^ 1) & 0xFFFF) + raw_deflate + trailer, "invalid data", "hand")


class Bits:
    """A DEFLATE bit writer: values least significant bit first, Huffman
    codes most significant bit first."""

    def __init__(self):
        self.out, self.acc, self.n = bytearray(), 0, 0

    def bits(self, v, n):
        self.acc |= v << self.n
        self.n += n
        while self.n >= 8:
            self.out.append(self.acc & 255)
            self.acc >>= 8
            self.n -= 8

    def code(self, c, n):
        self.bits(int(format(c, "0%db" % n)[::-1], 2), n)

    def done(self):
        if self.n:
            self.out.append(self.acc & 255)
        return bytes(self.out)


def fixed_lit(w, sym):
    if sym < 144:
        w.code(0x30 + sym, 8)
    elif sym < 256:
        w.code(0x190 + sym - 144, 9)
    elif sym < 280:
        w.code(sym - 256, 7)
    else:
        w.code(0xC0 + sym - 280, 8)


def wrap(deflate, raw):
    return bytes([31, 139, 8, 0, 0, 0, 0, 0, 0, 255]) + deflate + struct.pack("<II", zlib.crc32(raw) & 0xFFFFFFFF, len(raw) & 0xFFFFFFFF)


def far(nlit):
    """A fixed-Huffman block: `nlit` literals (bytes < 144, 8-bit codes), a
    258-byte match at distance 32,768, 100 literals and a second such match
    (its source crosses the point where the window wraps), end of block."""
    w = Bits()
    w.bits(1, 1)
    w.bits(1, 2)
    raw = bytearray()
    for _ in range(nlit):
        b = rnd.randrange(144)
        fixed_lit(w, b)
        raw.append(b)
    for k in range(2):
        fixed_lit(w, 285)  # length 258, no extra bits
        w.code(29, 5)  # distance code 29: 24,577 + 13 extra bits
        w.bits(32768 - 24577, 13)
        for _ in range(258):
            raw.append(raw[len(raw) - 32768] if len(raw) >= 32768 else 0)
        if k == 0:
            for _ in range(100):
                b = rnd.randrange(144)
                fixed_lit(w, b)
                raw.append(b)
    fixed_lit(w, 256)
    return w.done(), bytes(raw)


d32, r32 = far(32768)
ok("dist-32768", r32, wrap(d32, r32), "hand")
# one byte short of the window: the first match reaches one byte before the
# start (no distance code can say 32,769, so this is the boundary)
d32s, r32s = far(32767)
bad("dist-32768-past-start", wrap(d32s, r32s[:32767]), "invalid data", "hand")


def canon(lens):
    """Canonical Huffman codes {symbol: (code, length)} of the lengths {symbol: length} (0 = unused)."""
    syms = sorted((l, s) for s, l in lens.items() if l)
    code, prev, codes = 0, syms[0][0], {}
    for l, s in syms:
        code <<= l - prev
        prev = l
        codes[s] = (code, l)
        code += 1
    return codes


def dynamic(lit_lens, dist_lens, ndist=None, data=(97, 256), want_cross=False):
    """A dynamic-Huffman block of the literal / length symbols `data`, with
    the code lengths {symbol: length} given (HLIT 257, HDIST `ndist`, by
    default up to the largest distance symbol given). The code lengths are
    sent with the code length code 0, 1, 2 (2 bits), 16, 18 (3 bits): runs
    of 11 or more zeros as 18, runs of 3 to 6 of the previous length as 16.
    `want_cross`: assert that a 16 crosses from the literal / length table
    into the distance table."""
    w = Bits()
    w.bits(1, 1)
    w.bits(2, 2)
    if ndist is None:
        ndist = max(dist_lens) + 1
    w.bits(0, 5)  # HLIT: 257
    w.bits(ndist - 1, 5)
    order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
    cl = {0: 2, 1: 2, 2: 2, 16: 3, 18: 3}
    clc = canon(cl)
    w.bits(18 - 4, 4)  # HCLEN: up to symbol 1 (18 entries)
    for sym in order[:18]:
        w.bits(cl.get(sym, 0), 3)
    seq = [lit_lens.get(i, 0) for i in range(257)] + [dist_lens.get(i, 0) for i in range(ndist)]
    i, crossed = 0, False
    while i < len(seq):
        if seq[i] == 0:
            run = 1
            while i + run < len(seq) and seq[i + run] == 0 and run < 138:
                run += 1
            if run >= 11:
                w.code(*clc[18])
                w.bits(run - 11, 7)
                i += run
                continue
        elif i > 0 and seq[i] == seq[i - 1]:
            run = 1
            while i + run < len(seq) and seq[i + run] == seq[i - 1] and run < 6:
                run += 1
            if run >= 3:
                w.code(*clc[16])
                w.bits(run - 3, 2)
                crossed = crossed or (i < 257 <= i + run - 1)
                i += run
                continue
        w.code(*clc[seq[i]])
        i += 1
    assert crossed or not want_cross, "no 16 across the two tables"
    codes = canon(lit_lens)
    for sym in data:
        w.code(*codes[sym])
    out = bytes(97 for sym in data if sym == 97)
    return wrap(w.done(), out), out


# zlib's rules for dynamic codes: complete, except a code whose every used
# length is 1 (a single code); checked here against zlib itself
ok("dyn-single-distance-code", b"a", dynamic({97: 1, 256: 1}, {0: 1})[0], "hand")
bad("dyn-incomplete-literals", dynamic({97: 2, 256: 2}, {0: 1})[0], "invalid data", "hand")
bad("dyn-incomplete-distances", dynamic({97: 1, 256: 1}, {0: 2})[0], "invalid data", "hand")
# no distance code at all (one length, 0), and one 1-bit end-of-block code
ok("dyn-no-distance-code", b"a", dynamic({97: 1, 256: 1}, {0: 0}, ndist=1)[0], "hand")
ok("dyn-eob-only", b"", dynamic({256: 1}, {0: 0}, ndist=1, data=(256,))[0], "hand")
# a repeat (16) of the last literal / length code's length into the
# distance table
cross, _ = dynamic({97: 1, 255: 2, 256: 2}, {0: 2, 1: 2, 2: 2, 3: 2}, data=(97, 256), want_cross=True)
ok("dyn-repeat-across-tables", b"a", cross, "hand")
# the second member reaching back into the first one's data: each member
# has its own window
m2 = Bits()
m2.bits(1, 1)
m2.bits(1, 2)
fixed_lit(m2, 257)  # length 3
m2.code(0, 5)  # distance 1
fixed_lit(m2, 256)
bad("member-back-reference", gzc(b"abc") + wrap(m2.done(), b"abc"), "invalid data", "hand")
# (long header fields, a 64 KiB stored block and 1-byte pieces are built by
# the test itself, to keep these files small)

# refused streams
g = gzc(text(8000))
for cut in (1, 5, 9, 10, 11, 20, len(g) // 2, len(g) - 9, len(g) - 8, len(g) - 1):
    bad("cut-%d" % cut, g[:cut], "truncated")
for i in (len(g) // 2, len(g) - 8, len(g) - 4):
    b = bytearray(g)
    b[i] ^= 0x5A
    bad("flip-%d" % i, bytes(b), "gzip")
bad("not-gzip", b"PK\x03\x04hello, this is a zip file header", "not a gzip stream", "hand")
bad("method-7", bytes([31, 139, 7]) + g[3:], "invalid data")
bad("reserved-flag", bytes([31, 139, 8, 32]) + g[4:], "invalid data")
bad("trailing-newline", g + b"\n", "data after the end")
bad("trailing-zeros-16", g + bytes(16), "data after the end")
bad("trailing-text", g + b"HTTP/1.1 200 OK\r\n", "data after the end")
bad("block-type-3", bytes([31, 139, 8, 0, 0, 0, 0, 0, 0, 255, 0x07, 0, 0]), "invalid data", "hand")
bad("stored-len-mismatch", bytes([31, 139, 8, 0, 0, 0, 0, 0, 0, 255, 0x01, 5, 0, 5, 0]) + b"hello" + bytes(8), "invalid data", "hand")
# a fixed block whose first code is a distance back before the start
bad("distance-before-start", bytes([31, 139, 8, 0, 0, 0, 0, 0, 0, 255]) + bytes([0x63, 0x00, 0x02, 0x00]) + bytes(8), "gzip", "hand")
# an empty body: not a gzip stream at all, handed over empty (not run by zlib)
add("empty-body", b"", "hand", "ok", "0 %s" % fnv(b""))
# a decompression bomb: 8 MiB of zeros in about 8 KiB
bomb = bytes(8 << 20)
bomb_gz = gzc(bomb)
assert zlib_gunzip(bomb_gz) == bomb
add("bomb-8mib", bomb_gz, "zlib", "big", str(len(bomb)))

open("gzip_cases.bin", "wb").write(bytes(blob))
open("gzip_cases.txt", "w", newline="\n").write("\n".join(lines) + "\n")
print(len(lines), "cases,", len(blob), "bytes")
