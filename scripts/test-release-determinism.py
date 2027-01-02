"""Run with Python 3 on Linux/macOS. Exercise both archive formats without a bootstrap."""
import hashlib
import json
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
                    pkg = dest / ("pion-0.4.12-" + ("windows" if win else "linux") + "-x86_64")
                    for name in ("pionc", "qbe"):
                        exe = pkg / "bin" / (name + (".exe" if win else ""))
                        self.assertEqual(exe.read_text(), "out/" + name)
                        self.assertTrue(os.access(exe, os.X_OK))
                    self.assertFalse(os.access(pkg / "LICENSE", os.X_OK))
                for name in ("short", "a longer path"):
                    shutil.rmtree(self.work / name)

    def test_release_notes(self):
        wf_lines = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8").splitlines()
        start = next(
            i for i, line in enumerate(wf_lines)
            if line.strip() == "- name: Publish GitHub Release (draft, verify all 9 assets, then make public)"
        )
        run_idx = next(i for i in range(start + 1, len(wf_lines)) if wf_lines[i].strip() == "run: |")
        base_indent = len(wf_lines[run_idx]) - len(wf_lines[run_idx].lstrip()) + 2
        step_lines = []
        for line in wf_lines[run_idx + 1:]:
            if line.strip() and len(line) - len(line.lstrip()) < base_indent:
                break
            step_lines.append(line[base_indent:] if len(line) >= base_indent else "")
        script = "\n".join(step_lines) + "\n"
        self.assertNotIn("--generate-notes", script)
        self.assertIn("--notes-file", script)

        mock_bin = self.work / "mock-gh-bin"
        write(mock_bin / "gh", """#!/usr/bin/env python3
import json, os, shutil, sys

args = sys.argv[1:]
state_file = os.environ["MOCK_GH_STATE"]
state = json.loads(open(state_file, encoding="utf-8").read())
assets_dir = os.environ["MOCK_ASSETS_DIR"]

def save():
    open(state_file, "w", encoding="utf-8").write(json.dumps(state))

if args[:2] == ["release", "view"]:
    state["views"] += 1
    save()
    if state["views"] == 1:
        sys.stderr.write("release not found\\n")
        sys.exit(1)
    if "--json" in args:
        items = [{"name": n, "size": os.path.getsize(os.path.join(assets_dir, n))}
                 for n in sorted(os.listdir(assets_dir))]
        for item in items:
            print(f"{item['name']} {item['size']}")
    sys.exit(0)

if args[:3] == ["api", "-X", "POST"] and "releases/generate-notes" in args[3]:
    state["api_calls"] += 1
    save()
    if os.environ.get("MOCK_API_FAIL") == "1":
        sys.stderr.write("HTTP 422: body is too long\\n")
        sys.exit(1)
    raw = open(os.environ["MOCK_RAW_NOTES"], encoding="utf-8").read()
    sys.stdout.write(raw)
    if not raw.endswith("\\n"):
        sys.stdout.write("\\n")
    sys.exit(0)

if args[:2] == ["release", "create"]:
    state["create_args"] = args
    if "--notes-file" in args:
        nf = args[args.index("--notes-file") + 1]
        state["notes_written"] = open(nf, encoding="utf-8").read()
    save()
    sys.exit(0)

if args[:2] == ["release", "download"]:
    dest = args[args.index("-D") + 1]
    for name in os.listdir(assets_dir):
        shutil.copy2(os.path.join(assets_dir, name), os.path.join(dest, name))
    sys.exit(0)

if args[:2] == ["release", "edit"]:
    state["edited"] = args
    save()
    sys.exit(0)

sys.stderr.write(f"unexpected gh call: {args}\\n")
sys.exit(2)
""", 0o755)

        changelog = "**Full Changelog**: https://github.com/AFK-surf/pion/compare/v0.1.0...v0.2.0"
        short_body = "## What's Changed\n* feat: small release\n\n" + changelog
        exact_cap_body = ("a" * 100 + "\n") * 1100 + ("b" * (120_000 - 1100 * 101))
        self.assertEqual(len(exact_cap_body), 120_000)
        long_lines = "\n".join(f"* PR #{i}: change description item {i:04d} padding-text" for i in range(3000))
        over_with_cl = long_lines + "\n\n" + changelog
        self.assertGreater(len(over_with_cl), 125_000)
        over_no_cl = long_lines
        self.assertGreater(len(over_no_cl), 125_000)
        one_giant_line = "x" * 130_000 + "\n" + changelog

        cases = [
            ("short", short_body, False),
            ("exact_120k", exact_cap_body, False),
            ("over_with_changelog", over_with_cl, False),
            ("over_no_changelog", over_no_cl, False),
            ("single_giant_line", one_giant_line, False),
            ("api_empty", "", False),
            ("api_whitespace", "   \n  ", False),
            ("api_fail", short_body, True),
        ]

        asset_names = [
            "pion-0.2.0-darwin-arm64.tar.gz",
            "pion-0.2.0-darwin-arm64.tar.gz.sha256",
            "pion-0.2.0-linux-x86_64.tar.gz",
            "pion-0.2.0-linux-x86_64.tar.gz.sha256",
            "pion-0.2.0-linux-arm64.tar.gz",
            "pion-0.2.0-linux-arm64.tar.gz.sha256",
            "pion-0.2.0-windows-x86_64.zip",
            "pion-0.2.0-windows-x86_64.zip.sha256",
        ]
        sha_cmd = "sha256sum" if shutil.which("sha256sum") else None

        for name, raw_body, api_fail in cases:
            with self.subTest(case=name):
                case_dir = self.work / f"rn_{name}"
                assets_dir = case_dir / "release-assets"
                assets_dir.mkdir(parents=True)
                tmp_dir = case_dir / "tmp"
                tmp_dir.mkdir()
                bin_dir = case_dir / "bin"
                bin_dir.mkdir()
                if not sha_cmd:
                    write(bin_dir / "sha256sum", """#!/usr/bin/env python3
import hashlib, sys
if sys.argv[1:] == ["-c", "SHA256SUMS"]:
    for line in open("SHA256SUMS", encoding="utf-8"):
        want, path = line.strip().split()
        got = hashlib.sha256(open(path, "rb").read()).hexdigest()
        if want != got:
            sys.exit(1)
    sys.exit(0)
for p in sys.argv[1:]:
    print(f"{hashlib.sha256(open(p, 'rb').read()).hexdigest()}  {p}")
""", 0o755)
                sums = []
                for an in asset_names:
                    payload = f"payload-{an}\n".encode()
                    (assets_dir / an).write_bytes(payload)
                    sums.append(f"{hashlib.sha256(payload).hexdigest()}  {an}\n")
                (assets_dir / "SHA256SUMS").write_text("".join(sums), encoding="utf-8")

                raw_path = case_dir / "raw.txt"
                raw_path.write_text(raw_body, encoding="utf-8")
                state_path = case_dir / "state.json"
                state_path.write_text(json.dumps({"views": 0, "api_calls": 0}), encoding="utf-8")
                env = dict(
                    os.environ,
                    PATH=f"{mock_bin}:{bin_dir}:{os.environ['PATH']}",
                    TMPDIR=str(tmp_dir),
                    GH_REPO="AFK-surf/pion",
                    TAG="v0.2.0",
                    VERSION="0.2.0",
                    MOCK_GH_STATE=str(state_path),
                    MOCK_ASSETS_DIR=str(assets_dir),
                    MOCK_RAW_NOTES=str(raw_path),
                    MOCK_API_FAIL="1" if api_fail else "0",
                )
                subprocess.run(["sh", "-eu", "-c", script], cwd=case_dir, env=env, check=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                state = json.loads(state_path.read_text(encoding="utf-8"))
                self.assertEqual(state["api_calls"], 1)
                self.assertNotIn("--generate-notes", state["create_args"])
                self.assertIn("--notes-file", state["create_args"])
                self.assertIn("--draft=false", state["edited"])
                self.assertEqual(list(tmp_dir.iterdir()), [])
                self.assertFalse((case_dir / "verify-draft").exists())

                got = state["notes_written"]
                self.assertLessEqual(len(got), 120_000)
                if name in ("short", "exact_120k"):
                    self.assertEqual(got, raw_body)
                elif name == "over_with_changelog":
                    self.assertIn("truncated to fit GitHub's 125,000-character limit", got)
                    self.assertTrue(got.endswith("\n\n" + changelog))
                    prefix = got.split("\n\n...\n\n", 1)[0]
                    self.assertTrue(long_lines.startswith(prefix))
                    self.assertIn(prefix.split("\n")[-1], long_lines.split("\n"))
                elif name == "over_no_changelog":
                    self.assertIn("truncated to fit GitHub's 125,000-character limit", got)
                    self.assertIn("https://github.com/AFK-surf/pion/releases/tag/v0.2.0", got)
                    prefix = got.split("\n\n...\n\n", 1)[0]
                    self.assertIn(prefix.split("\n")[-1], long_lines.split("\n"))
                elif name == "single_giant_line":
                    self.assertIn("truncated to fit GitHub's 125,000-character limit", got)
                    self.assertTrue(got.endswith("\n\n" + changelog))
                else:
                    self.assertIn("Pion v0.2.0", got)
                    self.assertIn("https://github.com/AFK-surf/pion/releases/tag/v0.2.0", got)
                    self.assertIn("https://github.com/AFK-surf/pion/commits/v0.2.0", got)


if __name__ == "__main__":
    unittest.main(verbosity=2)
