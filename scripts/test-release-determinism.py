"""Run with Python 3 on Linux/macOS. Exercise both archive formats without a bootstrap."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import time
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def write(path, data, mode=0o644):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data)
    path.chmod(mode)


class Release(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        # Exercise the Windows script branches on a POSIX host.
        write(self.work / "uname", '#!/bin/sh\ncase "$1" in -s) echo "$HOST_OS";; *) echo x86_64;; esac\n', 0o755)
        self.env = dict(os.environ, PATH=f"{self.work}:{os.environ['PATH']}",
                        HOST_OS="MINGW64_NT", MSYSTEM_CARCH="x86_64")
        for name in list(self.env):
            if name.startswith("PION") or name == "SOURCE_DATE_EPOCH":
                del self.env[name]

    def test_qbe(self):
        src = self.work / "vendor/qbe"
        shutil.copytree(ROOT / "vendor/qbe", src)
        for name in ("build-qbe.sh", "python.sh", "win-arch.sh"):
            write(self.work / "scripts" / name, (ROOT / "scripts" / name).read_text())
        # Record the actual -D and link arguments instead of recompiling QBE.
        cc = self.work / "zig-cc"
        write(cc, """#!/bin/sh
args="$*"
while [ "$#" -gt 0 ]; do
    if [ "$1" = -o ]; then printf '%s\\n' "$args" > "$2"; exit; fi
    shift
done
exit 1
""", 0o755)

        script = self.work / "scripts/build-qbe.sh"
        env = dict(self.env, CC=str(cc))
        subprocess.run(["sh", script], cwd=self.work, check=True, env=env, stdout=subprocess.DEVNULL)
        args = (self.work / "out/qbe-build/main.o").read_text()
        original = re.search(r'PION_QBE_SRC_ID="([0-9a-f]{64})"', args)[1]
        print("QBE Windows x64", original)
        with self.subTest("Zig stack"):
            link = (self.work / "out/qbe").read_text()
            self.assertIn("-Wl,--stack,16777216", link)
            self.assertNotIn("--no-insert-timestamp", link)
        # The remaining cases exercise the fingerprint only. Run the same
        # script through its ID calculation without another compile/link pass.
        body = script.read_text()
        script.write_text(body[:body.index('\nQBE_ID_DEF=')] + '\necho "$QBE_SRC_ID"\n')

        def identity(arch="x86_64"):
            digest = subprocess.check_output(["sh", script], cwd=self.work, text=True,
                                             env=dict(env, MSYSTEM_CARCH=arch)).strip()
            self.assertRegex(digest, r"^[0-9a-f]{64}$")
            return digest

        for name in ("scratch.h", "extra.c"):
            with self.subTest(unused=name):
                path = src / name
                path.write_text("unused\n")
                self.assertEqual(original, identity())
            path.unlink()
        for path in src.rglob("*.[ch]"):
            path.write_bytes(path.read_bytes().replace(b"\r\n", b"\n").replace(b"\n", b"\r\n"))
        crlf = identity()
        print("QBE Windows x64 CRLF", crlf)
        with self.subTest("CRLF"):
            self.assertEqual(original, crlf)
        for name in ("main.c", "all.h", "amd64/all.h", "ops.h"):
            path = src / name
            before = path.read_bytes()
            path.write_bytes(before + b"/* changed */\r\n")
            self.assertNotEqual(crlf, identity(), name)
            path.write_bytes(before)
        self.assertNotEqual(crlf, identity("aarch64"))  # generated config.h

        write(src / "amd64/new.h", "/* new */")
        with (src / "amd64/all.h").open("a") as f:
            f.write('\n # include "new.h"\n')
        proc = subprocess.run(["sh", script], cwd=self.work, env=env, capture_output=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn(b"unlisted QBE include 'new.h'", proc.stderr)

    def test_stage(self):
        keep = ["pion.toml", "lib.pion", "src/sub.pion", "csrc/a.c", "csrc/sub/a.h",
                "csrc/not_test_data/a.inc", "src/not_test_data/lib.pion"]
        junk = [".DS_Store", ".tmp.pion", "lib.pion.orig", "lib_test.pion", "a.pion~",
                "csrc/a.o", "csrc/a.c.orig", "csrc/a_test_win.c", "csrc/a_test.c",
                "e2e/test.pion", "size/demo/pion.toml", "size/demo/main.pion", "testdata/x.bin"]
        dest = self.work / "stage"
        stage = ["sh", ROOT / "scripts/stage-std.sh"]
        env = dict(os.environ, PION_PY3="/missing")
        for i, files in enumerate((keep, reversed(keep + junk))):
            src = self.work / str(i)
            for name in files:
                write(src / "pkg" / name, name)
            write(dest / "stale", "old")
            subprocess.run([*stage, src, dest], env=env, check=True)
            self.assertEqual({p.relative_to(dest).as_posix(): p.read_text()
                              for p in dest.rglob("*") if p.is_file()},
                             {"pkg/" + name: name for name in keep})

        unknown = src / "pkg/csrc/new.xyz"
        write(unknown, "new source")
        proc = subprocess.run([*stage, src, dest], env=env, capture_output=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn(b"csrc/new.xyz", proc.stderr)
        unknown.unlink()

        write(src / "pkg/bad\nname.pion", "junk")
        proc = subprocess.run([*stage, src, dest], env=env, stderr=subprocess.PIPE)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn(b"control character", proc.stderr)

    def package(self, win, epoch, index, symlink=False):
        root = self.work / ("short", "a longer path")[index]
        for name in ("python", "win-arch", "toolchain", "stage-std", "package-release"):
            body = (ROOT / f"scripts/{name}.sh").read_text()
            # Stop after writing the checksum. The normal self-check needs a real
            # native compiler, covered by tests/e2e/p32a_toolchain.
            body = body.split("# --- Mandatory zero-env")[0]
            if name == "stage-std" and symlink:
                body += '\nln -s . "$DST/loop"\n'
            write(root / f"scripts/{name}.sh", body)
        # Keep the runtime file set, using the same small payloads as the
        # dummy binaries so repeated archive tests don't compress full sources.
        for path in (ROOT / "runtime").glob("pion_*"):
            if path.is_file():
                write(root / "runtime" / path.name, path.name)
        write(root / "std/pkg/pion.toml", '[package]\nname = "pkg"\n')
        write(root / "std/pkg/src/lib.pion", "// contents")
        # Compiling std C needs a real compiler: tests/e2e/prebuilt_std_c_obj covers it.
        write(root / "scripts/build-std-c-objs.sh",
              'mkdir -p "$2/lib/std-c-obj/t"\necho v1 > "$2/lib/std-c-obj/t/manifest.tsv"\n')
        for path in ("LICENSE", "THIRD_PARTY_NOTICES.md", "vendor/qbe/LICENSE",
                     "out/pionc", "out/qbe", "out/libpionrt.a", "out/libpionrt_prof.a"):
            write(root / path, path)
        stamp = 1650000000 + 60 * index
        for path in root.rglob("*"):
            os.utime(path, (stamp, stamp))
        env = dict(self.env, PIONC=str(root / "out/pionc"), HOST_OS="MINGW64_NT" if win else "Linux",
                   TZ=("UTC", "EST5")[index], TMPDIR=str(root))
        if epoch:
            env["SOURCE_DATE_EPOCH"] = str(epoch)
        elif index:
            env["SOURCE_DATE_EPOCH"] = ""  # equivalent to unset
        mask = ("022", "077")[index]
        cmd = ["sh", "-c", f"umask {mask} && sh scripts/package-release.sh"]
        if symlink:
            proc = subprocess.run(cmd, cwd=root, env=env, capture_output=True)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn(b"symlink in release archive:", proc.stderr)
            return
        subprocess.run(cmd, cwd=root, check=True, env=env, stdout=subprocess.DEVNULL)
        archive = next((root / "dist").glob("*.zip" if win else "*.tar.gz"))
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        self.assertEqual(Path(str(archive) + ".sha256").read_text().split()[0], digest)
        return archive, digest

    def test_symlink(self):
        self.package(False, 0, 0, symlink=True)

    def test_archives(self):
        for win in (False, True):
            for epoch in (0, 1700000000):
                with self.subTest(win=win, epoch=epoch):
                    archive, digest = self.package(win, epoch, 0)
                    other, second = self.package(win, epoch, 1)
                    self.assertEqual(digest, second)
                    print(archive.name, epoch, digest)
                    dest = other.parent / "extract"
                    dest.mkdir()
                    if win:
                        with zipfile.ZipFile(archive) as z:
                            names = z.namelist()
                            for entry in z.infolist():
                                mode = 0o755 if "/bin/" in entry.filename else 0o644
                                self.assertEqual(entry.external_attr >> 16, 0o100000 | mode)
                                self.assertEqual(entry.create_system, 3)
                                self.assertEqual(entry.date_time, time.gmtime(max(epoch, 315532800))[:6])
                                self.assertEqual(entry.compress_type, zipfile.ZIP_DEFLATED)
                        subprocess.run(["unzip", "-q", archive, "-d", dest], check=True)
                    else:
                        self.assertEqual(archive.read_bytes()[3:8], bytes(5))
                        with tarfile.open(archive) as t:
                            names = t.getnames()
                            for m in t:
                                mode = 0o755 if m.isdir() or "/bin/" in m.name else 0o644
                                self.assertEqual(m.mode, mode)
                                self.assertEqual((m.mtime, m.uid, m.gid, m.uname, m.gname, m.pax_headers),
                                                 (epoch, 0, 0, "", "", {}))
                        subprocess.run(["tar", "-xzf", archive, "-C", dest], check=True)
                    self.assertEqual(names, sorted(names))
                    pkg = dest / ("pion-0.2.0-" + ("windows" if win else "linux") + "-x86_64")
                    for name in ("pionc", "qbe"):
                        exe = pkg / "bin" / (name + (".exe" if win else ""))
                        self.assertEqual(exe.read_text(), "out/" + name)
                        self.assertTrue(os.access(exe, os.X_OK))
                    self.assertFalse(os.access(pkg / "LICENSE", os.X_OK))
                for name in ("short", "a longer path"):
                    shutil.rmtree(self.work / name)


if __name__ == "__main__":
    unittest.main(verbosity=2)
