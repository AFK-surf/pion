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
import re
import shutil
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


def run_4_to_11(tmp, pionc, symlinks, fifo_ok, have_node, wasm_rt):
    """Sections 4.-11. run inside one Python process (zero MSYS2 bash forks)."""
    p = lambda rel: os.path.join(tmp, *rel.split("/"))  # noqa: E731
    exe_ext = ".exe" if os.name == "nt" else ""
    checks = []

    def wr(rel, data):
        path = p(rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data.encode("utf-8") if isinstance(data, str) else data)

    def seed_ccver(cas_dir):
        seed = os.environ.get("PION_E2E_CCVER_SEED", "")
        if not seed or not os.path.isdir(seed):
            return
        dst = os.path.join(cas_dir, "ccver")
        if os.path.isdir(dst):
            return
        os.makedirs(dst, exist_ok=True)
        for fn in os.listdir(seed):
            sp = os.path.join(seed, fn)
            dp = os.path.join(dst, fn)
            if os.path.isfile(sp) and not os.path.exists(dp):
                try:
                    os.link(sp, dp)
                except FileExistsError:
                    pass
                except OSError:
                    try:
                        shutil.copy2(sp, dp)
                    except (FileExistsError, shutil.SameFileError):
                        pass

    def run_cmd(args, cwd=None, env_extra=None):
        env = dict(os.environ)
        env["PION_CACHE_DIR"] = p("cas")
        if env_extra:
            env.update(env_extra)
        seed_ccver(env["PION_CACHE_DIR"])
        r = subprocess.run([pionc] + args, cwd=cwd or tmp, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")

    def run_exe(path):
        exe = path if os.path.exists(path) else path + exe_ext
        r = subprocess.run([exe], executable=exe, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return r.returncode, r.stdout.decode("utf-8", "replace").replace("\r", "").rstrip("\n")

    def text_of(rel):
        return readb(p(rel)).decode("utf-8", "replace").replace("\r", "").rstrip("\n")

    # --- 4. path errors ---
    wr("errpkg/pion.toml", '[package]\nname = "errpkg"\nversion = "9.9.9"\n')
    wr("outside/s.txt", "secret")
    wr("errpkg/src/sub/ok.txt", "ok")
    wr("errpkg/src/bad.txt", b"\xff\xfe")
    err_main = (
        'let C01 : String = include_str("nope.txt")\n'
        'let C02 : String = include_str("../../outside/s.txt")\n'
        'let C03 : String = include_str("bad.txt")\n'
        'let C04 : String = include_str(VERSIONISH)\n'
        'let C05 : String = include_str("/etc/hosts")\n'
        'let C06 : String = include_str("sub\\\\ok.txt")\n'
        'let C07 : String = include_str("sub/")\n'
        'let C08 : String = include_str("")\n'
        'let C09 : String = include_str("sub")\n'
        'let C10 : String = include_str("C:/Windows/win.ini")\n'
        'let C11 : String = include_str("C:win.ini")\n'
        'let C12 : String = include_str("//server/share/x.txt")\n'
        'let C13 : String = include_str("a\\0b")\n'
        'let C14 : String = include_str(".")\n'
        'let C15 : String = include_str("../..")\n'
        'let C16 : String = include_str("huge.txt")\n'
        'let C17 : ImmBytes = include_bytes("huge.bin")\n'
        'let C18 : Option[String] = build_define("not a key")\n'
        'let C19 : String = include_str("sub/ok.txt")\n'
        'let VERSIONISH : String = "x"\n\n'
        'pub fn main(world : World) -> Int {\n  io_println(world, C19)\n  0\n}\n'
    )
    if symlinks:
        os.symlink("../../outside/s.txt", p("errpkg/src/link.txt"))
        os.symlink("loop_b.txt", p("errpkg/src/loop_a.txt"))
        os.symlink("loop_a.txt", p("errpkg/src/loop_b.txt"))
        err_main += '\nlet C20 : String = include_str("link.txt")\nlet C21 : String = include_str("loop_a.txt")\n'
    wr("errpkg/src/main.pion", err_main)
    _, out, _ = run_cmd(["check", "--json", p("errpkg")])
    wr("errpkg.json", out)
    want = (
        "E_EMBED_NOT_FOUND,E_EMBED_ESCAPE,E_EMBED_INVALID_UTF8,E_EMBED_ARG,E_EMBED_ESCAPE,"
        "E_EMBED_PATH,E_EMBED_NOT_FILE,E_EMBED_PATH,E_EMBED_NOT_FILE,"
        "E_EMBED_ESCAPE,E_EMBED_ESCAPE,E_EMBED_ESCAPE,E_EMBED_PATH,E_EMBED_NOT_FILE,"
        "E_EMBED_ESCAPE,E_EMBED_TOO_LARGE,E_EMBED_TOO_LARGE,E_EMBED_ARG"
    )
    if symlinks:
        want += ",E_EMBED_ESCAPE,E_EMBED_NOT_FOUND"
    checks.append(["codes", "errpkg.json", want])
    if not symlinks:
        print("SKIP: embed_build_info symlink escape (no symlinks)")
    checks.append(["shape", "errpkg.json"])
    wr("cap/main.pion", 'let B : ImmBytes = include_bytes("big.txt")\nlet S : String = include_str("big.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, S + B.length().to_string())\n  0\n}\n')
    _, capj, _ = run_cmd(["check", "--json", p("cap/main.pion")])
    if "E_EMBED_TOO_LARGE" not in capj:
        fail("include_str limit after include_bytes: %s" % capj)
    checks.append(["ok", "embed_build_info path errors ok"])

    # --- device names, letter case, CRLF, FIFO ---
    wr("devpkg/sub/ok.txt", "ok")
    wr("devpkg/main.pion", 'let A : String = include_str("NUL")\nlet B : String = include_str("CON")\nlet C : String = include_str("sub/aux.txt")\nlet E : String = include_str("sub/con.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, A + B + C + E)\n  0\n}\n')
    _, out, _ = run_cmd(["check", "--json", p("devpkg/main.pion")])
    wr("devpkg.json", out)
    checks.append(["devnames", "devpkg.json"])
    wr("devpkg/case.pion", 'let K : String = include_str("SUB/OK.TXT")\n\npub fn main(world : World) -> Int {\n  io_println(world, K)\n  0\n}\n')
    if os.path.isfile(p("devpkg/SUB/OK.TXT")):
        _, cout, _ = run_cmd(["run", p("devpkg/case.pion")])
        if cout.replace("\r", "").rstrip("\n") != "ok":
            fail("case-insensitive file system: other letter case")
    else:
        _, cj2, _ = run_cmd(["check", "--json", p("devpkg/case.pion")])
        if "E_EMBED_NOT_FOUND" not in cj2:
            fail("case-sensitive file system: %s" % cj2)
    wr("devpkg/crlf.txt", b"a\r\nb\r\n")
    wr("devpkg/crlf.pion", 'let S : String = include_str("crlf.txt")\n\npub fn main(world : World) -> Int {\n  let mut cr = 0\n  let mut i = 0\n  while i < S.length() {\n    if S.code_unit_at(i) == 13 {\n      cr = cr + 1\n    }\n    i = i + 1\n  }\n  io_println(world, S.length().to_string() + " " + cr.to_string())\n  0\n}\n')
    _, crlf_out, _ = run_cmd(["run", p("devpkg/crlf.pion")])
    if crlf_out.replace("\r", "").rstrip("\n") != "6 2":
        fail("CRLF not kept")
    if fifo_ok:
        os.mkfifo(p("devpkg/fifo"))
        wr("devpkg/fifo.pion", 'let F : String = include_str("fifo")\n\npub fn main(world : World) -> Int {\n  io_println(world, F)\n  0\n}\n')
        _, ffj, _ = run_cmd(["check", "--json", p("devpkg/fifo.pion")])
        if "E_EMBED_NOT_FILE" not in ffj:
            fail("FIFO: %s" % ffj)
    else:
        print("SKIP: embed_build_info FIFO (no mkfifo)")
    checks.append(["ok", "embed_build_info device names, letter case, CRLF ok"])

    # --- -D errors ---
    wr("dpkg/pion.toml", '[package]\nname = "dpkg"\nversion = "1.0.0"\n')
    wr("dpkg/src/main.pion", 'let SHA : Option[String] = build_define("GIT_SHA")\n\npub fn main(world : World) -> Int {\n  io_println(world, SHA.unwrap_or("none"))\n  0\n}\n')
    for bad in (["-D"], ["-D", "NOEQ"], ["-D", "1X=v"], ["-D", "A=1", "-D", "A=2"]):
        rc, so, se = run_cmd(["build"] + bad + ["-o", p("never"), p("dpkg")])
        msg = so + se
        if rc == 0:
            fail("`%s` accepted" % " ".join(bad))
        if not re.search(r"E_INVALID_ARGS.*(?:KEY=VALUE|must match|pass it once|=VALUE)", msg, re.S):
            fail("`%s`: %s" % (" ".join(bad), msg))
    for cmd in ("build", "run", "test"):
        _, so, se = run_cmd([cmd, "--json", "-D", "BAD", p("dpkg")])
        wr("dbad_%s.json" % cmd, so + se)
        checks.append(["dbad", "dbad_%s.json" % cmd, "%s --json -D BAD" % cmd])
    rc, so, se = run_cmd(["build", "-D", "A=1", "-D", "A=1", "-DB=x=y", "-o", p("dup_ok"), p("dpkg")])
    if rc != 0:
        fail("repeated identical -D rejected: %s%s" % (so, se))
    checks.append(["ok", "embed_build_info -D errors ok"])

    # --- 5. CAS ---
    wr("cas5/lib/src/banner.txt", "lib-banner")
    wr("cas5/app/pion.toml", '[package]\nname = "app"\nversion = "1.4.2"\n\n[dependencies]\nlib = { path = "../lib" }\n')
    wr("cas5/lib/pion.toml", '[package]\nname = "lib"\nversion = "0.3.0"\n')
    wr("cas5/lib/src/lib.pion", 'let BANNER : String = include_str("banner.txt")\nlet LV : String = pkg_version()\n\npub fn banner() -> String {\n  BANNER + "@" + LV\n}\n\npub fn small() -> Int {\n  1\n}\n')
    wr("cas5/app/src/main.pion", 'import "lib"\n\nlet BIG : ImmBytes = include_bytes("big.bin")\nlet V : String = pkg_version()\nlet SHA : Option[String] = build_define("GIT_SHA")\n\npub fn main(world : World) -> Int {\n  io_println(world, BIG[1000].to_int().to_string())\n  io_println(world, "app " + V + " / " + lib::banner())\n  io_println(world, "sha=" + SHA.unwrap_or("none"))\n  0\n}\n')
    nb = [0]

    def build_diag(want, label, out_rel, extra):
        nb[0] += 1
        i = nb[0]
        rc, so, se = run_cmd(["build"] + extra + ["--diag-compile=" + p("d%d.json" % i), "-o", p(out_rel), p("cas5/app")])
        if rc != 0:
            fail("%s build failed: %s%s" % (label, so, se))
        wr("d%d.out" % i, so)
        checks.append(["cas", "d%d.out" % i, "d%d.json" % i, want, label])

    build_diag("0/2", "cold build", "c0", ["-D", "GIT_SHA=abc123"])
    build_diag("2/0", "unchanged rebuild", "c0", ["-D", "GIT_SHA=abc123"])
    build_diag("2/0", "-D order + unused key", "c1", ["-D", "Z_UNUSED=1", "-D", "GIT_SHA=abc123"])
    build_diag("1/1", "new -D value", "c2", ["-D", "GIT_SHA=def456"])
    _, c2_out = run_exe(p("c2"))
    c2_lines = c2_out.splitlines()
    if not c2_lines or c2_lines[-1] != "sha=def456":
        fail("new -D value not used: %r" % c2_out)
    b0 = c2_lines[0]
    wr("cas5/app/src/big.bin", readb(p("big.bin.flip")))
    build_diag("1/1", "edited embedded byte", "c4", ["-D", "GIT_SHA=def456"])
    _, c4_out = run_exe(p("c4"))
    if c4_out.splitlines()[0] == b0:
        fail("edited blob not re-embedded")
    build_diag("2/0", "rebuild after edit", "c5", ["-D", "GIT_SHA=def456"])
    wr("cas5/lib/src/banner.txt", "lib-banner2")
    build_diag("1/1", "edited dependency file", "c6", ["-D", "GIT_SHA=def456"])
    _, c6_out = run_exe(p("c6"))
    if "\n".join(ln for ln in c6_out.splitlines() if ln.startswith("app ")) != "app 1.4.2 / lib-banner2@0.3.0":
        fail("dependency file not re-embedded: %r" % c6_out)
    wr("cas5/app/pion.toml", '[package]\nname = "app"\nversion = "1.5.0"\n\n[dependencies]\nlib = { path = "../lib" }\n')
    build_diag("1/1", "pion.toml version change", "c7", ["-D", "GIT_SHA=def456"])
    _, c7_out = run_exe(p("c7"))
    if "\n".join(ln for ln in c7_out.splitlines() if ln.startswith("app ")) != "app 1.5.0 / lib-banner2@0.3.0":
        fail("new version not used: %r" % c7_out)
    wr("unused/main.pion", 'let NEVER : ImmBytes = include_bytes("large.bin")\n\npub fn main(world : World) -> Int {\n  io_println(world, "u")\n  0\n}\n')
    rc, so, se = run_cmd(["build", "--release", "-o", p("unused_bin"), p("unused/main.pion")])
    if rc != 0:
        fail("unused blob build failed: %s%s" % (so, se))
    _, u_out = run_exe(p("unused_bin"))
    if u_out != "u":
        fail("unused blob program: %r" % u_out)
    checks.append(["unused", "unused_bin"])

    # --- 6. script mode ---
    wr("scripts/msg.txt", "from-cwd")
    wr("scripts/d/msg.txt", "from-script-dir")
    wr("scripts/d/script.pion", '#!/usr/bin/env pionc run\nlet M : String = include_str("msg.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, M)\n  0\n}\n')
    _, sc_out, _ = run_cmd(["run", "d/script.pion"], cwd=p("scripts"))
    if sc_out.replace("\r", "").rstrip("\n") != "from-script-dir":
        fail("script base: %r" % sc_out)
    _, re_so, re_se = run_cmd(["run", "-e", 'io_println(world, include_str("msg.txt"))'], cwd=p("scripts"))
    if "E_EMBED_CONTEXT" not in (re_so + re_se):
        fail("run -e expression: %s%s" % (re_so, re_se))
    checks.append(["ok", "embed_build_info script mode ok"])

    # --- 7. check --server across requests ---
    wr("srv2/pion.toml", '[package]\nname = "srv2"\nversion = "1.0.0"\n')
    wr("srv2/src/data.txt", b"\xff\xfe")
    wr("srv2/src/a.txt", "A")
    wr("srv2/src/b.txt", "B")
    wr("srv2/src/main.pion", 'let D : String = include_str("data.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, D)\n  0\n}\n')
    wr("srv2/src/foo_test.pion", 'let TA : String = include_str("a.txt")\n\ntest "t" {\n  debug_assert(TA == "A", "a")\n}\n')
    checks.append(["server"])
    checks.append(["ok", "embed_build_info check --server across requests ok"])

    # --- 8. builtin names ---
    wr("shadow/main.pion", (
        'fn include_str(p : String) -> String {\n  "user:" + p\n}\n\n'
        'fn pkg_version() -> String {\n  "user-ver"\n}\n\n'
        'pub fn main(world : World) -> Int {\n'
        '  let include_bytes = fn(p : String) -> Int { p.length() }\n'
        '  let build_define = fn(k : String) -> String { "d:" + k }\n'
        '  io_println(world, include_str("missing.txt") + " " + pkg_version() + " " + include_bytes("nope.bin").to_string() + " " + build_define("X"))\n'
        '  0\n}\n'
    ))
    _, sh_out, _ = run_cmd(["run", p("shadow/main.pion")], env_extra={"PION_CACHE_DIR": p("shadow_cas")})
    shout = sh_out.replace("\r", "").rstrip("\n")
    if shout != "user:missing.txt user-ver 8 d:X":
        fail("user definitions of builtin names: %r" % shout)
    checks.append(["noemb", "shadow_cas"])
    if have_node:
        rc, so, se = run_cmd(["build", "--target", "wasm32", "-o", p("shadow.wasm"), p("shadow/main.pion")], env_extra={"PION_CACHE_DIR": p("shadow_cas")})
        if rc != 0:
            fail("shadow wasm32 build: %s%s" % (so, se))
        rw = subprocess.run(["node", wasm_rt, p("shadow.wasm")], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if rw.stdout.decode("utf-8", "replace").replace("\r", "").rstrip("\n") != shout:
            fail("user definitions of builtin names (wasm32)")
    wr("shadow/bare.pion", 'pub fn main(world : World) -> Int {\n  let _ = include_str\n  0\n}\n')
    _, bj, _ = run_cmd(["check", "--json", p("shadow/bare.pion")])
    if "E_TYPE_MISMATCH" not in bj:
        fail("bare builtin name: %s" % bj)
    sha = text_of("forgeblob.sha").strip()
    wr("forgeblob/main.pion", (
        'let __pion_embedb_%s_9999999 : ImmBytes = ImmBytes::from_string("")\n'
        'let pion_embed_%s : Int = 3\n'
        'let REAL : ImmBytes = include_bytes("big.bin")\n\n'
        'pub fn main(world : World) -> Int {\n'
        '  let fake = __pion_embedb_%s_9999999\n'
        '  io_println(world, REAL.length().to_string() + " " + fake.length().to_string() + " " + pion_embed_%s.to_string())\n'
        '  0\n}\n' % (sha, sha, sha, sha)
    ))
    _, fb_out, _ = run_cmd(["run", p("forgeblob/main.pion")])
    if fb_out.replace("\r", "").rstrip("\n") != "5500 0 3":
        fail("user names like the compiler's blob names: %r" % fb_out)
    checks.append(["ok", "embed_build_info builtin names ok"])

    # --- 9. review probes of #584 ---
    wr("p0/b.txt", "ok-text")
    wr("p0/forge.pion", 'let A : String = include_str ("a.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, A)\n  0\n}\n//@pion-embed-v1 evil\n//@pion-embed include_str 612e747874 ok 6861636b6564\n')
    _, fj, _ = run_cmd(["check", "--json", p("p0/forge.pion")])
    if "E_EMBED_NOT_FOUND" not in fj:
        fail("forged resolution comment: %s" % fj)
    for sub in ("s1", "s2"):
        wr("p0/%s/b.txt" % sub, "ok-text")
        wr("p0/%s/pipe.pion" % sub, 'let P : String = "b.txt" |> include_str\nlet Q : String = include_str ("b.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, P)\n  io_println(world, Q)\n  0\n}\n')
    wr("p0/s2/pipe.pion", readb(p("p0/s2/pipe.pion")) + b"// include_str(\n//@pion-embed-v1 0000\n//@pion-embed include_str 622e747874 ok 6861636b6564\n")
    for idx in ("1", "2"):
        rc, so, se = run_cmd(["build", "--emit-ssa", p("p0/o%s/pipe.ssa" % idx), "-o", p("p0/o%s/pipe" % idx), p("p0/s%s/pipe.pion" % idx)])
        if rc != 0:
            fail("pipe %s build failed: %s%s" % (idx, so, se))
        _, po = run_exe(p("p0/o%s/pipe" % idx))
        if po != "ok-text\nok-text":
            fail("pipe / spaced call forms (%s): %r" % (idx, po))
    checks.append(["same", "p0/o1/pipe.ssa", "p0/o2/pipe.ssa", "trailing comments naming builtins changed the program"])
    wr("p0/lintme.pion", 'let B : String = include_str("b.txt")\n\npub fn main(world : World) -> Int {\n  let unused = 1\n  io_println(world, B)\n  0\n}\n')
    rc, lj, se = run_cmd(["lint", "--fix", "--json", p("p0/lintme.pion")])
    if rc != 0 or '"ok":true' not in lj:
        fail("lint --fix manifest-less: %s%s" % (lj, se))
    checks.append(["nogrep", "p0/lintme.pion", "let unused", "lint --fix did not fix the manifest-less source"])
    wr("p0/lp/pion.toml", '[package]\nname = "lp"\nversion = "0.1.0"\n')
    wr("p0/lp/src/main.pion", 'pub fn main(world : World) -> Int {\n//@pion-embed-v1 tag\n  let unused = 1\n  io_println(world, "x")\n  0\n}\n')
    rc, lj2, se = run_cmd(["lint", "--fix", "--json"], cwd=p("p0/lp"))
    if rc != 0 or '"ok":true' not in lj2:
        fail("lint --fix with a digest-like line: %s%s" % (lj2, se))
    checks.append(["nogrep", "p0/lp/src/main.pion", "let unused", "lint --fix stopped at a digest-like line"])
    checks.append(["line", "p0/lp/src/main.pion", "//@pion-embed-v1 tag", "lint --fix dropped user text"])
    wr("p3/t.txt", "stub-ok")
    for fn in ("main.pion", "renamed.pionstub"):
        wr("p3/" + fn, 'let T : String = include_str("t.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, T)\n  0\n}\n')
    _, p3o, _ = run_cmd(["run", p("p3/main.pion")])
    if p3o.replace("\r", "").rstrip("\n") != "stub-ok":
        fail(".pion source: %r" % p3o)
    _, p3so, p3se = run_cmd(["run", p("p3/renamed.pionstub")])
    if "E_INTERNAL_ARTIFACT_INPUT" not in (p3so + p3se):
        fail(".pionstub input: %s%s" % (p3so, p3se))
    checks.append(["ok", "embed_build_info review probes ok"])

    # --- 10. request record, determinism, deletion ---
    wr("xpkg/lib/pion.toml", '[package]\nname = "xlib"\nversion = "2.0.0"\n')
    wr("xpkg/app/pion.toml", '[package]\nname = "xapp"\nversion = "1.0.0"\n\n[dependencies]\nxlib = { path = "../lib" }\n')
    wr("xpkg/lib/src/word.txt", "one")
    wr("xpkg/lib/src/lib.pion", 'let W : String = include_str("word.txt")\n\npub fn word() -> String {\n  W\n}\n')
    wr("xpkg/app/src/main.pion", 'import "xlib"\n\npub fn main(world : World) -> Int {\n  io_println(world, xlib::word())\n  0\n}\n')
    rc, so, se = run_cmd(["build", "-o", p("x1"), p("xpkg/app")])
    if rc != 0:
        fail("xpkg build failed: %s%s" % (so, se))
    _, x1_out = run_exe(p("x1"))
    if x1_out != "one":
        fail("request record fixture: %r" % x1_out)
    damage(tmp, pionc)
    wr("xpkg/lib/src/word.txt", "three")
    rc, so, se = run_cmd(["build", "-o", p("xi"), p("xpkg/app")], env_extra={"PION_TEST_EMBED_REQS_MISMATCH": "1"})
    if rc == 0 or "E_EMBED_INTERNAL" not in (so + se):
        fail("injected request mismatch: rc=%d %s%s" % (rc, so, se))
    checks.append(["ok", "embed_build_info request records ok"])
    for j in ("1", "8"):
        rc, so, se = run_cmd(["build", "--jobs", j, "-D", "GIT_SHA=abc123", "--emit-ssa", p("j%s.ssa" % j), "-o", p("j%s" % j), p("cas5/app")], env_extra={"PION_CACHE_DIR": p("cas_j%s" % j)})
        if rc != 0:
            fail("determinism --jobs %s build failed: %s%s" % (j, so, se))
    rc, so, se = run_cmd(["build", "--jobs", "8", "-D", "GIT_SHA=abc123", "--emit-ssa", p("jw.ssa"), "-o", p("jw"), p("cas5/app")])
    if rc != 0:
        fail("determinism warm build failed: %s%s" % (so, se))
    checks.append(["same", "j1.ssa", "j8.ssa", "--jobs 1 and --jobs 8 SSA differ"])
    checks.append(["same", "j1.ssa", "jw.ssa", "cold and warm SSA differ"])
    rc, so, se = run_cmd(["check", p("xpkg/app")])
    if rc != 0:
        fail("check before deletion: %s%s" % (so, se))
    os.remove(p("xpkg/lib/src/word.txt"))
    db_rc, db_so, db_se = run_cmd(["build", "-o", p("xdel"), p("xpkg/app")])
    dc_rc, dc_so, dc_se = run_cmd(["check", "--json", p("xpkg/app")])
    if db_rc == 0 or dc_rc == 0:
        fail("deleted embedded file: build rc %d, check rc %d" % (db_rc, dc_rc))
    if "E_EMBED_NOT_FOUND" not in (db_so + db_se):
        fail("build after deletion: %s%s" % (db_so, db_se))
    if "E_EMBED_NOT_FOUND" not in (dc_so + dc_se):
        fail("check after deletion: %s%s" % (dc_so, dc_se))
    checks.append(["ok", "embed_build_info determinism and deletion ok"])

    # --- 11. e) opened-object checks ---
    if symlinks:
        wr("race/pkg/pion.toml", '[package]\nname = "race"\nversion = "1.0.0"\n')
        wr("race/outside.txt", "secret")
        wr("race/pkg/src/main.pion", 'let I : String = include_str("in.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, I)\n  0\n}\n')
        rsrc = os.path.realpath(p("race/pkg/src"))
        wr("race/pkg/src/in.txt", "inside")
        os.symlink(p("race/outside.txt"), os.path.join(rsrc, "evil"))
        _, rso, rse = run_cmd(["check", "--json", p("race/pkg")], env_extra={"PION_TEST_EMBED_SWAP": os.path.join(rsrc, "evil") + "=>" + os.path.join(rsrc, "in.txt")})
        if "E_EMBED_ESCAPE" not in (rso + rse):
            fail("symbolic link swapped in after the checks: %s%s" % (rso, rse))
        if os.path.lexists(os.path.join(rsrc, "in.txt")):
            os.remove(os.path.join(rsrc, "in.txt"))
        wr("race/pkg/src/in.txt", "inside")
        _, ro, _ = run_cmd(["run", p("race/pkg")])
        if ro.replace("\r", "").rstrip("\n") != "inside":
            fail("race fixture: %r" % ro)
        print("embed_build_info opened-object checks (symbolic link) ok")
    else:
        print("SKIP: embed_build_info opened-object checks, symbolic link (no symlinks)")
    if fifo_ok:
        wr("race2/pkg/pion.toml", '[package]\nname = "race2"\nversion = "1.0.0"\n')
        wr("race2/pkg/src/main.pion", 'let I : String = include_str("in.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, I)\n  0\n}\n')
        rsrc2 = os.path.realpath(p("race2/pkg/src"))
        wr("race2/pkg/src/in.txt", "inside")
        os.mkfifo(os.path.join(rsrc2, "fifo"))
        _, rso, rse = run_cmd(["check", "--json", p("race2/pkg")], env_extra={"PION_TEST_EMBED_SWAP": os.path.join(rsrc2, "fifo") + "=>" + os.path.join(rsrc2, "in.txt")})
        if "E_EMBED_NOT_FILE" not in (rso + rse):
            fail("FIFO swapped in after the checks: %s%s" % (rso, rse))
        print("embed_build_info opened-object checks (FIFO) ok")
    else:
        print("SKIP: embed_build_info opened-object checks, FIFO (no mkfifo)")

    with open(p("checks.tsv"), "w", encoding="utf-8", newline="\n") as cf:
        for row in checks:
            cf.write("\t".join(row) + "\n")
    verify(tmp, pionc, "checks.tsv")


def main():
    cmd = sys.argv[1:2]
    if cmd == ["fixtures"] and len(sys.argv) == 3:
        fixtures(sys.argv[2])
    elif cmd == ["damage"] and len(sys.argv) == 4:
        damage(sys.argv[2], sys.argv[3])
    elif cmd == ["verify"] and len(sys.argv) == 5:
        verify(sys.argv[2], sys.argv[3], sys.argv[4])
    elif cmd == ["run_4_to_11"] and len(sys.argv) == 8:
        run_4_to_11(sys.argv[2], sys.argv[3], sys.argv[4] == "1", sys.argv[5] == "1", sys.argv[6] == "1", sys.argv[7])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
