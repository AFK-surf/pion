"""The records a multi-file build keeps in `usig/<key>.rec`, as files.

    unit_recs.py unpack <cas> <dir>   write every record to <dir>/<name>
    unit_recs.py pack <dir> <cas>     put them back (the cache has one .rec)

`<name>` is `<source sha256>.{sig,sigh,stub,peff,fsig,fsigh}` or `<unit key>.objs`.
"""
import os
import sys

MAGIC = b"urec1\n"


def rec_files(cas):
    d = os.path.join(cas, "usig")
    names = sorted(os.listdir(d)) if os.path.isdir(d) else []
    return [os.path.join(d, f) for f in names if f.endswith(".rec")]


def parse(data):
    assert data.startswith(MAGIC) and data.endswith(b"\nend\n"), "malformed .rec"
    out, i = {}, len(MAGIC)
    while data[i:] != b"end\n":
        nl = data.index(b"\n", i)
        name, size = data[i:nl].decode().split(" ")
        start, i = nl + 1, nl + 1 + int(size)
        assert data[i:i + 1] == b"\n" and name not in out, f"malformed record {name}"
        out[name] = data[start:i]
        i += 1
    return out


def read(cas):
    """Every record of the cache in file order."""
    out = {}
    for p in rec_files(cas):
        with open(p, "rb") as f:
            out.update(parse(f.read()))
    return out


def write(path, recs):
    with open(path, "wb") as f:
        f.write(MAGIC)
        for name, body in recs.items():
            f.write(f"{name} {len(body)}\n".encode() + body + b"\n")
        f.write(b"end\n")


def main(argv):
    if argv[0] == "unpack":
        os.makedirs(argv[2], exist_ok=True)
        for old in os.listdir(argv[2]):
            os.remove(os.path.join(argv[2], old))
        for name, body in read(argv[1]).items():
            with open(os.path.join(argv[2], name), "wb") as f:
                f.write(body)
    else:
        (path,) = rec_files(argv[2])
        d = argv[1]
        recs = {}
        for n in sorted(os.listdir(d)):
            with open(os.path.join(d, n), "rb") as f:
                recs[n] = f.read()
        write(path, recs)


if __name__ == "__main__":
    main(sys.argv[1:])
