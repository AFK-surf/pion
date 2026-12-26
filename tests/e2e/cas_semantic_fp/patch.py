"""Helpers for run_e2e.sh: make byte-different copies of toolchain binaries.

  patch.py doctor <json-file> <field>       print cache_fp.<field> (or a top-level path field)
  patch.py buildid <src> <dst>              copy an ELF executable with its NT_GNU_BUILD_ID flipped
  patch.py hex <src> <dst> <old64> <new64>  copy a file with one 64-hex string replaced (exactly once)
  patch.py qbeid <src> <dst> <new64>        copy qbe with its PION-QBE-SRC-ID marker replaced
  patch.py pad <src> <dst>                  copy a file with trailing bytes appended
  patch.py armember <src> <dst>             copy an `ar` archive with an extra unindexed text member
"""
import json, struct, sys


def die(msg):
    sys.stderr.write("patch.py: " + msg + "\n")
    sys.exit(1)


def read(p):
    with open(p, "rb") as f:
        return bytearray(f.read())


def write(p, data):
    with open(p, "wb") as f:
        f.write(data)


def build_id_span(b):
    if b[:4] != b"\x7fELF" or b[4] != 2 or b[5] != 1:
        die("not a little-endian ELF64 file")
    phoff = struct.unpack_from("<Q", b, 0x20)[0]
    phentsize, phnum = struct.unpack_from("<HH", b, 0x36)
    for i in range(phnum):
        off = phoff + i * phentsize
        p_type, _flags, p_offset = struct.unpack_from("<IIQ", b, off)
        p_filesz = struct.unpack_from("<Q", b, off + 0x20)[0]
        if p_type != 4:  # PT_NOTE
            continue
        pos, end = p_offset, p_offset + p_filesz
        while pos + 12 <= end:
            namesz, descsz, ntype = struct.unpack_from("<III", b, pos)
            name_off = pos + 12
            desc_off = name_off + ((namesz + 3) & ~3)
            if ntype == 3 and bytes(b[name_off:name_off + namesz]).rstrip(b"\0") == b"GNU":
                return desc_off, descsz
            pos = desc_off + ((descsz + 3) & ~3)
    die("no NT_GNU_BUILD_ID note")


def main(argv):
    cmd = argv[1]
    if cmd == "doctor":
        doc = json.load(open(argv[2]))
        field = argv[3]
        if field in ("qbe", "rt_lib"):
            print(doc[field]["path"])
        else:
            print(doc.get("cache_fp", {}).get(field, ""))
    elif cmd == "buildid":
        b = read(argv[2])
        off, n = build_id_span(b)
        for i in range(off, off + n):
            b[i] ^= 0x5A
        write(argv[3], b)
    elif cmd == "hex":
        b = read(argv[2])
        old, new = argv[4].encode(), argv[5].encode()
        if len(old) != 64 or len(new) != 64 or b.count(old) != 1:
            die("expected exactly one %s in %s (found %d)" % (argv[4], argv[2], b.count(old)))
        i = b.find(old)
        b[i:i + 64] = new
        write(argv[3], b)
    elif cmd == "qbeid":
        b = read(argv[2])
        tag = b"\nPION-QBE-SRC-ID:"
        if b.count(tag) != 1:
            die("expected exactly one PION-QBE-SRC-ID marker in " + argv[2])
        i = b.find(tag) + len(tag)
        b[i:i + 64] = argv[4].encode()
        write(argv[3], b)
    elif cmd == "pad":
        b = read(argv[2])
        write(argv[3], b + b"\0pion-e2e-pad\n")
    elif cmd == "armember":
        b = read(argv[2])
        if b[:8] != b"!<arch>\n":
            die("not an ar archive")
        if len(b) % 2:
            b += b"\n"
        data = b"pion e2e: an unindexed member changes the archive bytes only\n"
        hdr = b"zz_e2e_pad.txt/".ljust(16) + b"0".ljust(12) + b"0".ljust(6) + b"0".ljust(6) + b"644".ljust(8)
        hdr += str(len(data)).encode().ljust(10) + b"`\n"
        write(argv[3], b + hdr + data + (b"\n" if len(data) % 2 else b""))
    else:
        die("unknown command " + cmd)


main(sys.argv)
