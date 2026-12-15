"""The Python steps of run_e2e.sh sections 4.-11., one interpreter each instead
of one per check (process creation is the slow part on Windows / MSYS2).
TMP is the script's temporary directory (a native path on Windows); every
other path is relative to it.

usage:
  python3 checks.py fixtures TMP
      The directories of sections 4.-11. and their generated files: the sparse
      files over the size limits, the include_str limit file, the CAS blob and
      its copy with byte 1000 flipped (big.bin.flip, copied over it in 5.), the
      unused 300 KB blob, the blob whose SHA-256 names the forged symbols
      (forgeblob.sha).
  python3 checks.py damage TMP PIONC
      10.: request records truncated, altered or of another version are a
      plain miss that is rebuilt (each mode, then a build and run of xpkg).
  python3 checks.py verify TMP PIONC CHECKS
      The checks run_e2e.sh wrote to TMP/CHECKS, one per line, tab-separated, in
      order (the `ok` lines print as their checks pass):
        codes FILE WANT                  `check --json` codes, joined by ",", are WANT
        shape FILE                       every diagnostic has a fix-it; the 2nd is at 2:20
        devnames FILE                    4 diagnostics, every one E_EMBED_*
        dbad FILE LABEL                  a `--json -D BAD` error object
        cas OUT JSON WANT LABEL          build stdout + "hit/miss" is WANT
        unused FILE                      the unused-blob program is < 300000 B (prints its size)
        noemb DIR                        no request record (*.emb) under DIR
        same A B LABEL                   byte for byte equal
        nogrep FILE TEXT LABEL           no line of FILE contains TEXT
        line FILE TEXT LABEL             a line of FILE is exactly TEXT
        server                           7.: check --server across requests (srv2)
        ok TEXT                          print TEXT
"""
import hashlib
import json
import os
import random
import subprocess
import sys


def fail(msg):
    sys.stdout.flush()
    sys.stderr.write("FAIL: embed_build_info: %s\n" % msg)
    sys.exit(1)


def readb(path):
    with open(path, "rb") as f:
        return f.read()


def writeb(path, data):
    with open(path, "wb") as f:
        f.write(data)


DIRS = ["cas", "probe", "errpkg/src/sub", "outside", "cap", "devpkg/sub", "dpkg/src", "cas5/app/src",
        "cas5/lib/src", "unused", "scripts/d", "srv2/src", "shadow", "forgeblob", "p0/s1", "p0/s2", "p0/o1",
        "p0/o2", "p0/lp/src", "p3", "xpkg/lib/src", "xpkg/app/src", "race/pkg/src", "race2/pkg/src"]


def fixtures(tmp):
    p = lambda rel: os.path.join(tmp, *rel.split("/"))  # noqa: E731
    for d in DIRS:
        os.makedirs(p(d), exist_ok=True)
    # 4. Sparse files over the 16 MiB / 256 MiB limits: refused from their size alone.
    for rel, n in (("errpkg/src/huge.txt", (16 << 20) + 1), ("errpkg/src/huge.bin", (256 << 20) + 1)):
        with open(p(rel), "wb") as f:
            f.seek(n - 1)
            f.write(b"x")
    # 4. The include_str limit holds after include_bytes read the same file.
    writeb(p("cap/big.txt"), b"a" * ((16 << 20) + 100))
    # 5. The app's embedded blob, and the same with one byte changed.
    big = bytes(random.Random(3).getrandbits(8) for _ in range(5000))
    writeb(p("cas5/app/src/big.bin"), big)
    flip = bytearray(big)
    flip[1000] ^= 1
    writeb(p("big.bin.flip"), bytes(flip))
    # 5. A blob only an unused `let` holds.
    writeb(p("unused/large.bin"), bytes(range(256)) * 1200)
    # 8. User names like the compiler's blob names.
    blob = b"x" * 5500
    writeb(p("forgeblob/big.bin"), blob)
    writeb(p("forgeblob.sha"), hashlib.sha256(blob).hexdigest().encode() + b"\n")


def damage(tmp, pionc):
    obj = os.path.join(tmp, "cas", "obj")
    app = os.path.join(tmp, "xpkg", "app")
    exe_ext = ".exe" if os.name == "nt" else ""
    for mode in ("truncate", "alter", "version"):
        embs = sorted(os.path.join(obj, f) for f in os.listdir(obj) if f.endswith(".emb"))
        if not embs:
            fail("no request record (*.emb) to damage (%s)" % mode)
        for f in embs:
            b = readb(f)
            if mode == "truncate":
                b = b[:len(b) // 2]
            elif mode == "alter":
                b = bytearray(b)
                b[-3] ^= 1
                b = bytes(b)
            else:
                b = b.replace(b"pion-embed-req-v1", b"pion-embed-req-v0", 1)
            writeb(f, b)
        out = os.path.join(tmp, "xr_" + mode)
        r = subprocess.run([pionc, "build", "-o", out, app])
        if r.returncode != 0:
            sys.exit(r.returncode)
        exe = out if os.path.exists(out) else out + exe_ext
        r = subprocess.run([exe], executable=exe, stdout=subprocess.PIPE)
        if r.stdout.replace(b"\r", b"").rstrip(b"\n") != b"one":
            fail("damaged request record (%s)" % mode)


def server(pionc, root):
    # 7. check --server across requests: files change between requests.
    src = os.path.join(root, "src")
    main = 'let D : String = include_str("data.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, D)\n  0\n}\n'
    test_b = 'let TB : String = include_str("b.txt")\n\ntest "t" {\n  debug_assert(TB == "B", "b")\n}\n'
    p = subprocess.Popen([pionc, "check", "--server", root], stdin=subprocess.PIPE, stdout=subprocess.PIPE, encoding="utf-8", errors="replace")
    try:

        def ask(i, **kw):
            r = dict(id=i, **kw)
            p.stdin.write(json.dumps(r) + "\n")
            p.stdin.flush()
            return json.loads(p.stdout.readline())

        def codes(r):
            return [d["code"] for d in r["diagnostics"]]

        def put(name, data):
            with open(os.path.join(src, name), "wb") as f:
                f.write(data)
        assert codes(ask(1, files={"src/main.pion": main})) == ["E_EMBED_INVALID_UTF8"]
        put("data.txt", b"now valid")
        assert codes(ask(2, files={"src/main.pion": main})) == []
        os.remove(os.path.join(src, "data.txt"))
        assert codes(ask(3, files={"src/main.pion": main})) == ["E_EMBED_NOT_FOUND"]
        put("data.txt", b"back")
        assert codes(ask(4, files={"src/main.pion": main})) == []
        p.stdin.write(json.dumps({"id": 50, "reload": True}) + "\n")
        p.stdin.flush()
        assert json.loads(p.stdout.readline())["ok"]
        assert codes(ask(5, include_tests=True, files={"src/foo_test.pion": test_b})) == []
        assert codes(ask(6, include_tests=True)) == []
        test_c = test_b.replace("b.txt", "c.txt")
        assert codes(ask(7, include_tests=True, files={"src/foo_test.pion": test_c})) == ["E_EMBED_NOT_FOUND"]
        assert codes(ask(8, include_tests=True, files={"src/foo_test.pion": test_b})) == []
        assert codes(ask(9, include_tests=True)) == []
        assert codes(ask(10)) == []
        assert codes(ask(11, files={"src/main.pion": main.replace("data.txt", "a.txt")})) == []
        # A builtin in a function body: refused per request too.
        bad = 'pub fn main(world : World) -> Int {\n  io_println(world, include_str("a.txt"))\n  0\n}\n'
        assert codes(ask(12, files={"src/main.pion": bad})) == ["E_EMBED_CONTEXT"]
    finally:
        # (also when an assertion failed: the server never outlives the check)
        try:
            p.stdin.close()
        except OSError:
            pass
        try:
            p.wait(timeout=60)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
            raise


def subst_text(path):
    """What `X="$(cat FILE)"` holds: the text without its trailing newlines."""
    return readb(path).decode("utf-8", "replace").rstrip("\n")


def verify(tmp, pionc, checks):
    p = lambda rel: os.path.join(tmp, *rel.split("/"))  # noqa: E731
    with open(p(checks), encoding="utf-8") as f:
        rows = [ln.rstrip("\n").split("\t") for ln in f if ln.strip()]
    for row in rows:
        kind, a = row[0], row[1:]
        if kind == "ok":
            print(a[0])
        elif kind == "codes":
            cj = subst_text(p(a[0]))
            try:
                got = ",".join(d["code"] for d in json.loads(cj)["diagnostics"])
            except Exception as e:
                got = "(%r)" % e
            if got != a[1]:
                fail("check --json codes: got %s want %s\n%s" % (got, a[1], cj))
        elif kind == "shape":
            try:
                d = json.loads(subst_text(p(a[0])))["diagnostics"]
                assert all(x["fixit"] for x in d), "every diagnostic carries a fix-it"
                assert d[1]["line"] == 2 and d[1]["col"] == 20, d[1]
            except Exception as e:
                sys.stderr.write("%r\n" % (e,))
                fail("diagnostic shape")
        elif kind == "devnames":
            dj = subst_text(p(a[0]))
            try:
                d = json.loads(dj)["diagnostics"]
                assert len(d) == 4 and all(x["code"].startswith("E_EMBED_") for x in d), d
            except Exception as e:
                sys.stderr.write("%r\n" % (e,))
                fail("device names: %s" % dj)
        elif kind == "dbad":
            dj = subst_text(p(a[0]))
            try:
                d = json.loads(dj)
                assert not d["ok"] and d["code"] == "E_INVALID_ARGS" and "-D BAD=VALUE" in d["error"], d
            except Exception as e:
                sys.stderr.write("%r\n" % (e,))
                fail("%s: %s" % (a[1], dj))
        elif kind == "cas":
            try:
                c = json.load(open(p(a[1])))["cas"]
                r = (readb(p(a[0])).decode("utf-8", "replace") + "%d/%d\n" % (c["hit"], c["miss"])).rstrip("\n")
            except Exception as e:
                r = "(%r)" % (e,)
            if r != a[2]:
                fail("%s: hit/miss %s, want %s" % (a[3], r, a[2]))
        elif kind == "unused":
            exe = p(a[0])
            if not os.path.exists(exe) and os.path.exists(exe + ".exe"):
                exe += ".exe"
            ub = os.path.getsize(exe)
            if not ub < 300000:
                fail("unused 300 KB blob kept in the binary (%d B)" % ub)
            print("embed_build_info CAS keys ok (unused blob: %d B)" % ub)
        elif kind == "noemb":
            if any(f.endswith(".emb") for _, _, fs in os.walk(p(a[0])) for f in fs):
                fail("a user definition of a builtin name recorded a compile-time request")
        elif kind == "same":
            if readb(p(a[0])) != readb(p(a[1])):
                fail(a[2])
        elif kind == "nogrep":
            if any(a[1].encode() in ln for ln in readb(p(a[0])).split(b"\n")):
                fail(a[2])
        elif kind == "line":
            lines = [ln[:-1] if ln.endswith(b"\r") else ln for ln in readb(p(a[0])).split(b"\n")]
            if a[1].encode() not in lines:
                fail(a[2])
        elif kind == "server":
            try:
                server(pionc, p("srv2"))
            except Exception as e:
                sys.stderr.write("%r\n" % (e,))
                fail("check --server across requests")
        else:
            fail("unknown check %r" % (kind,))


def main():
    cmd = sys.argv[1:2]
    if cmd == ["fixtures"] and len(sys.argv) == 3:
        fixtures(sys.argv[2])
    elif cmd == ["damage"] and len(sys.argv) == 4:
        damage(sys.argv[2], sys.argv[3])
    elif cmd == ["verify"] and len(sys.argv) == 5:
        verify(sys.argv[2], sys.argv[3], sys.argv[4])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
