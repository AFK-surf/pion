"""Offline command-line and protocol tests. No network, Docker or compiler needed."""

import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import pion_repro as repro

H = "a" * 64
REV = "b" * 40
URL = "https://example.org/project.git"
IMAGE = "registry.example.org/tc@sha256:" + H
TREE = hashlib.sha256(b"source").hexdigest()


def manifest():
    return dict(schema="pion-prov-v1", target="amd64_sysv",
                compiler=dict(id=f"v1:{H}:{H}", qbe_src_id=H, git_rev=REV),
                build=dict(profile="release", release=True, strip=True, wasm_names=False,
                           no_direct_obj=False, wasm_opt="disabled", defines={"FMT": "json"},
                           mver=None, iosver=None, sign_id=None),
                link=dict(linker_kind="lld", rt_sha256=H, env_image=None),
                layer1_sha256=H,
                packages=[dict(name="app", role="root", source=dict(kind="local"),
                               tree_sha256=TREE)])


def encode(m):
    return json.dumps(m, separators=(",", ":")).encode()


class Schema(unittest.TestCase):
    def test_boundaries_and_duplicate_keys(self):
        raw = encode(manifest())
        full = raw.replace(b'"json"', b'"json' + b'x' * (repro.LIMIT - len(raw)) + b'"')
        repro.parse_manifest(full + b"\n")
        for bad in [raw + b" ", full.replace(b'"json', b'"jsonx'), b'{"target":"rv64",' + raw[1:],
                    b"\xff", b"[" * 2000, b"null", b'{"x":1}', b"[]"]:
            with self.subTest(bad=bad[:10]), self.assertRaises(repro.Invalid):
                repro.parse_manifest(bad)

    def test_targets_linkers_and_revisions(self):
        self.assertEqual(len(repro.TARGETS), 14)
        for target in repro.TARGETS:
            m = manifest()
            m["target"] = target
            if target in ("rv64", "amd64_apple"):
                del m["layer1_sha256"]
            if target == "wasm32":
                m["link"] = dict(linker_kind=None, rt_sha256=None, env_image=None)
            repro.parse_manifest(encode(m))
        for linker in ("bfd", "ld64", "lld", "mold", "lld-link", "link", "elf_link_x64"):
            m = manifest()
            m["link"].update(linker_kind=linker, env_image=IMAGE)
            m["packages"][0]["source"] = dict(kind="git", url=URL, rev=H, subdir="")
            repro.parse_manifest(encode(m))

    def test_reject_bad_types_and_free_text_at_every_level(self):
        m = manifest()
        for obj, key, bad in [
            (m, "schema", ["pion-prov-v2", None]), (m, "target", ["all", "-o", []]),
            (m, "packages", [None, [], [m["packages"][0]] * 2]),
            (m, "layer1_sha256", [None, "ABC", H + "\n"]),
            (m["compiler"], "git_rev", ["main"]), (m["compiler"], "id", [H]),
            (m["compiler"], "qbe_src_id", ["z" * 64]), (m["build"], "profile", ["dev"]),
            (m["build"], "release", [1, "true"]), (m["build"], "wasm_opt", ["true"]),
            (m["build"], "wasm_opt_ver", ["1"]), (m["build"], "sign_id", ["--help"]),
            (m["build"], "mver", ["1;cmd"]), (m["build"], "iosver", ["2.0\n"]),
            (m["build"], "defines", [[], {"-D": "bad"}, {"1": ""}, {"A": 1},
                                      {"A": "x\0"}, {"A": "x\n"}, {"A": "\ud800"}]),
            (m["link"], "linker_kind", ["cc", None, "-o"]),
            (m["link"], "env_image", ["latest", "-x@sha256:" + H, IMAGE + ":tag", IMAGE[:-1]]),
            (m["packages"][0], "name", ["../app", ".", "..", "", "a/b"]),
            (m["packages"][0], "tree_sha256", [REV]),
            (m["packages"][0], "source", [None, {"kind": "local", "url": URL}]),
        ]:
            for value in bad:
                with self.subTest(key=key, value=value), patch.dict(obj, {key: value}):
                    with self.assertRaises(repro.Invalid):
                        repro.parse_manifest(encode(m))
        for obj in [m, m["build"], m["link"], m["compiler"], m["packages"][0],
                    m["packages"][0]["source"]]:
            for key in ["flags", "libs", "frameworks"]:
                with patch.dict(obj, {key: ["--evil"]}), self.assertRaises(repro.Invalid):
                    repro.parse_manifest(encode(m))

    def test_package_names_and_canonical_fields(self):
        m = manifest()
        for name in ("report.tmp.old", "a..b", "0", "-h", ".hidden"):
            m["packages"][0]["name"] = name
            repro.parse_manifest(encode(m))
        for bad in (dict(m, compiler={}), dict(m, link=dict(reversed(list(m["link"].items())))),
                    dict(m, build=dict(m["build"], defines={"Z": "", "A": ""}))):
            with self.assertRaises(repro.Invalid):
                repro.parse_manifest(encode(bad))

    def test_git_source(self):
        m = manifest()
        s = m["packages"][0]["source"] = dict(kind="git", url=URL, rev=REV, subdir="")
        for key, values in [
            ("url", ["http://example.org/a", "https://user@example.org/a", "file:///tmp/x",
                     "ssh://example.org/a", "ext::cmd", "https://example.org\\@host/a",
                     "https://example.org%40host/a", URL + "?a", URL + "#b", URL + "\n"]),
            ("rev", [REV.upper(), REV[:-1], REV + "0", "main", "--all", REV + "\n"]),
            ("subdir", ["/app", "a/../b", "..", ".", "a//b", "a/./b", "a/", "C:/a", "a\\b", "a\0b", None]),
        ]:
            for value in values:
                with self.subTest(key=key, value=value), patch.dict(s, {key: value}):
                    with self.assertRaises(repro.Invalid):
                        repro.parse_manifest(encode(m))


# The stub uses actual file bytes for both tree and binary comparisons.
STUB = f'#!{sys.executable} -S\n' + r'''
import hashlib, json, os, sys
from pathlib import Path
here = Path(__file__).parent
cmd, *args = sys.argv[1:]
with (here / "log").open("a") as log:
    print(json.dumps([cmd, *args]), file=log)
assert os.environ["GIT_ALLOW_PROTOCOL"] == "https"
assert os.environ["GIT_TERMINAL_PROMPT"] == "0"
assert "GIT_DIR" not in os.environ and "PION_ZIG" not in os.environ
if cmd == "tree-hash":
    assert args[0] == "--" and Path(args[1]).is_absolute()
    print(hashlib.sha256((Path(args[1]) / "src").read_bytes()).hexdigest())
elif cmd == "provenance":
    assert args[:2] == ["--json", "--"] and Path(args[2]).is_absolute()
    sys.stdout.buffer.write(Path(args[2]).read_bytes().split(b"|", 1)[1])
elif cmd == "doctor":
    print(json.dumps({"std": {"path": str(here / "std")}}))
elif cmd == "build":
    assert "--locked" in args and "--offline" in args
    assert Path("src").read_bytes() == b"source"
    expected = json.loads((here / "manifest").read_bytes())["build"]["no_direct_obj"]
    assert (os.environ.get("PION_NO_DIRECT_OBJ") == "1") == expected
    Path(args[args.index("-o") + 1]).write_bytes((here / "product").read_bytes())
else:
    sys.exit(1)
'''


class Replay(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.src = self.base / "local source"
        self.src.mkdir()
        (self.src / "src").write_bytes(b"source")
        self.pionc = self.base / "pionc"
        self.pionc.write_text(STUB)
        self.pionc.chmod(0o755)
        self.log = self.base / "log"
        self.product = self.base / "product"
        self.binary = self.base / "-binary"
        self.file = self.base / "manifest"
        self.m = manifest()
        self.local = ["--map-local", "app=" + str(self.src)]
        self.write()

    def write(self):
        self.file.write_bytes(encode(self.m))
        self.binary.write_bytes(b"bin|" + encode(self.m))
        self.product.write_bytes(self.binary.read_bytes())

    def invoke(self, status, *args, binary=False):
        stream = io.StringIO()
        source = [str(self.binary)] if binary else ["--manifest", str(self.file)]
        with contextlib.redirect_stdout(stream), patch.dict(os.environ, GIT_DIR="/bad", PION_ZIG="bad"):
            code = repro.main(["--json", "--pionc", str(self.pionc), *source, *args])
        result = json.loads(stream.getvalue())
        self.assertIn("untrusted", result["notice"])
        self.assertEqual(status, result["status"], result)
        self.assertEqual(code, 0 if status.startswith("verified") else 1)
        return result

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def test_binary_and_manifest_l2(self):
        self.invoke("verified_l2", *self.local, binary=True)
        self.assertEqual([a[0] for a in self.calls()], ["provenance", "tree-hash", "build"])
        self.invoke("verified_l2", *self.local, "--mode", "l2", "--expected-sha256",
                    repro.digest(self.binary))
        self.invoke("rejected_invalid_manifest", *self.local, "--mode", "l2")
        self.invoke("mismatch", *self.local, "--expected-sha256", H, binary=True)

    def test_independent_digest_cannot_verify_an_unrelated_manifest(self):
        self.file.write_bytes(encode(dict(self.m, layer1_sha256="0" * 64)))
        self.invoke("mismatch", *self.local, "--mode", "l2", "--expected-sha256",
                    repro.digest(self.product))

    def test_only_explicit_l1_can_accept_different_bytes(self):
        self.product.write_bytes(b"different|" + encode(self.m))
        self.invoke("rejected_invalid_manifest", *self.local)
        self.invoke("verified_l1", *self.local, "--mode", "l1")
        self.invoke("verified_l1", *self.local, "--mode", "l1", binary=True)
        r = self.invoke("mismatch", *self.local, binary=True)
        self.invoke("mismatch", *self.local, "--expected-sha256", repro.digest(self.binary))
        self.assertNotEqual(r["l2"]["expected"], r["l2"]["actual"])
        self.invoke("mismatch", *self.local, "--mode", "l2", binary=True)
        self.product.write_bytes(b"bin|" + encode(dict(self.m, layer1_sha256="0" * 64)))
        self.invoke("mismatch", *self.local, binary=True)
        self.invoke("mismatch", *self.local, "--mode", "l1")

    def test_unsupported_without_fetch(self):
        del self.m["layer1_sha256"]
        for target in ["rv64", "amd64_apple", "amd64_sysv"]:
            self.m["target"] = target
            self.m["build"]["no_direct_obj"] = target == "amd64_sysv"
            self.write()
            self.invoke("unsupported_l1", "--mode", "l1")
        self.assertFalse(self.log.exists())
        self.invoke("verified_l2", *self.local, "--mode", "l2", binary=True)
        self.product.write_bytes(b"different|" + encode(self.m))
        self.invoke("mismatch", *self.local, binary=True)

    def test_invalid_inputs_before_build(self):
        self.invoke("rejected_invalid_manifest", "--mode", "l1")
        self.invoke("rejected_invalid_manifest", *self.local, "--mode", "l1", "--env-image", IMAGE)
        self.file.write_bytes(b"x" * (repro.LIMIT + 1))
        self.invoke("rejected_invalid_manifest")
        self.assertFalse(self.log.exists())
        self.binary.write_bytes(b"no provenance")
        self.invoke("rejected_invalid_manifest", binary=True)
        self.binary.write_bytes(b"bin|" + self.file.read_bytes())
        self.invoke("rejected_invalid_manifest", binary=True)
        self.write()
        (self.src / "src").write_text("dirty")
        self.invoke("mismatch", *self.local, "--mode", "l1")
        self.assertEqual([a[0] for a in self.calls()], ["provenance", "provenance", "tree-hash"])
        (self.src / "link").symlink_to(self.binary)
        self.invoke("rejected_invalid_manifest", *self.local, "--mode", "l1")

    def test_argv_std_local_and_warnings(self):
        self.m["compiler"] = dict(id=None, qbe_src_id=None, git_rev=None)
        self.m["target"] = "wasm32"
        payload = "debug --help; $(echo 'x')"
        self.m["build"].update(wasm_names=True, defines={"MY_VAR": payload})
        dep = self.src / "lib"
        std = self.base / "std/os"
        dep.mkdir()
        std.mkdir(parents=True)
        for path in [dep, std]:
            (path / "src").write_bytes(b"source")
        self.m["packages"] += [
            dict(name="lib", role="dep", source=dict(kind="local", subdir="lib"), tree_sha256=TREE),
            dict(name="os", role="std", source=dict(kind="std", subdir="std/os"), tree_sha256=TREE),
        ]
        self.write()
        self.invoke("rejected_invalid_manifest", *self.local, "--mode", "l1")
        r = self.invoke("verified_l1", *self.local, "--mode", "l1", "--map-local", f"lib={dep}")
        self.assertEqual(len(r["warnings"]), 3)
        commands = self.calls()
        self.assertEqual(sum(cmd[0] == "tree-hash" for cmd in commands), 3)
        argv = next(cmd for cmd in commands if cmd[0] == "build")
        self.assertEqual(argv[-6:], ["--release", "--strip", "--wasm-names", "--no-wasm-opt",
                                     "-D", "MY_VAR=" + payload])

    def test_dev_sign_id_and_wasm_opt(self):
        self.m["build"].update(profile="dev", release=False, strip=False, sign_id="org.example.app")
        self.write()
        self.invoke("verified_l1", *self.local, "--mode", "l1")
        argv = next(cmd for cmd in self.calls() if cmd[0] == "build")
        self.assertEqual(argv[-5:], ["--dev", "--sign-id", "org.example.app", "-D", "FMT=json"])
        self.m["target"] = "wasm32"
        for opt in ("applied", "absent"):
            self.m["build"].update(profile="release", release=True, sign_id=None, wasm_opt=opt)
            self.write()
            self.invoke("verified_l1", *self.local, "--mode", "l1")
            self.assertNotIn("--no-wasm-opt", self.calls()[-2])

    def test_l1_requires_same_package_trees(self):
        self.m["packages"][0]["tree_sha256"] = "0" * 64
        self.product.write_bytes(b"bin|" + encode(self.m))
        r = self.invoke("mismatch", *self.local, "--mode", "l1")
        self.assertIn("trees differ", r["error"])

    def test_bounded_diagnostics(self):
        # More than a pipeful on both streams, including an echoed define.
        program = ("import sys; sys.stderr.write('discard' + 'x'*100000); "
                   "sys.stdout.write('y'*100000); sys.stderr.write(sys.argv[-1] + '\\nlast error'); "
                   "sys.exit(2)")
        for capture in (True, False):
            with self.assertRaises(repro.Mismatch) as failure:
                repro.run([sys.executable, "-c", program, "-D", "KEY=private-value"],
                          self.base, repro.environment(self.base), capture)
            msg = str(failure.exception)
            self.assertTrue(msg.endswith("last error"))
            self.assertLessEqual(len(msg.split(" failed: ")[1]), 2048)
            self.assertNotIn("discard", msg)
            self.assertNotIn("private-value", msg)
            self.assertNotIn(program, msg)

    def test_pinned_image(self):
        self.m["link"]["env_image"] = IMAGE
        self.write()
        with patch.object(repro, "run") as forbidden:
            for ref in ("", "latest", IMAGE.replace("registry", "other"), IMAGE[:-1] + "0"):
                self.invoke("rejected_invalid_manifest", *self.local, "--mode", "l1", "--env-image", ref)
            forbidden.assert_not_called()
        run = repro.run
        client = {"DOCKER_HOST": "unix:///run/example/docker.sock", "XDG_RUNTIME_DIR": "/run/example"}

        def docker(argv, cwd, env, capture):
            self.assertEqual(argv[:3], ["docker", "run", "--rm"])
            for flag in ("--network=none", "--pull=never", "--read-only", "--entrypoint=pionc"):
                self.assertIn(flag, argv)
            for key, value in client.items():
                self.assertEqual(env[key], value)
                self.assertNotIn(key, argv)
                self.assertNotIn(value, argv)
            self.assertEqual(env["PION_TOOLCHAIN_IMAGE"], IMAGE)
            self.assertEqual(argv[argv.index("--") + 1], IMAGE)
            return run([str(self.pionc)] + argv[argv.index(IMAGE) + 1:], cwd, env, capture)

        # A manifest with a valid image still defaults to the host compiler.
        report = self.invoke("verified_l2", *self.local, binary=True)
        self.assertEqual(report["warnings"], ["manifest declares link.env_image but --env-image was not provided"])
        with patch.dict(os.environ, client), patch.object(repro, "run", docker):
            self.assertTrue(client.keys().isdisjoint(repro.environment(self.base)))
            report = self.invoke("verified_l1", *self.local, "--mode", "l1", "--env-image", IMAGE)
            self.assertEqual(report["warnings"], [])

    def test_git_offline_transport(self):
        # Exercise a real checkout. Replace only the network hop inside this test.
        env = repro.environment(self.base)

        def git(*args):
            return subprocess.check_output(["git", *args], cwd=self.src, env=env).decode().strip()

        git("init", "-q", "--template=")
        (self.src / "pkg").mkdir()
        (self.src / "src").rename(self.src / "pkg/src")
        (self.src / "outside").symlink_to("pkg/src")
        git("add", "pkg/src", "outside")
        self.assertTrue(git("ls-files", "-s", "outside").startswith("120000 "))
        git("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "app")
        rev = git("rev-parse", "HEAD")
        s = dict(kind="git", url=URL, rev=rev, subdir="pkg")
        self.m["packages"][0]["source"] = s
        self.m["packages"].append(dict(name="dep", role="dep", source=dict(s), tree_sha256=TREE))
        self.write()
        with patch.object(repro, "run") as forbidden:
            self.invoke("rejected_invalid_manifest", "--mode", "l1")
            self.invoke("rejected_invalid_manifest", "--mode", "l1", "--allow-host", "example.org.invalid")
            forbidden.assert_not_called()
        run = repro.run

        def transport(argv, cwd, env, capture=False):
            if argv[0] == "git":
                self.assertEqual(env["GIT_ALLOW_PROTOCOL"], "https")
                self.assertEqual(env["GIT_TERMINAL_PROMPT"], "0")
                for setting in ["core.symlinks=false", "core.fsmonitor=false",
                                "core.hooksPath=/dev/null", "http.followRedirects=false"]:
                    self.assertIn(setting, argv)
                if "fetch" in argv:
                    self.assertEqual(argv[-3:], ["--", URL, rev])
                    argv = argv[:-2] + [str(self.src), rev]
                    env = dict(env, GIT_ALLOW_PROTOCOL="file")
            return run(argv, cwd, env, capture)

        with patch.object(repro, "run", transport):
            for mode in ("l1", "l2"):
                self.invoke("verified_" + mode, "--mode", mode, "--allow-host", "example.org", binary=True)
        self.assertEqual(sum(cmd[0] == "tree-hash" for cmd in self.calls()), 4)


if __name__ == "__main__":
    unittest.main()
