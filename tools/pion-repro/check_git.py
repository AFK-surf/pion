"""Real locked Git + C build and replay, using only temporary local Git remotes."""

import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from unittest.mock import patch

import pion_repro as repro


def check(work, pionc):
    url = "https://example.org/demo/"
    env = repro.environment(work)
    env.update(GIT_AUTHOR_DATE="2000-01-01T00:00:00Z", GIT_COMMITTER_DATE="2000-01-01T00:00:00Z")
    # Only this fixture translates HTTPS to local file transport.
    env.update(GIT_ALLOW_PROTOCOL="file", GIT_CONFIG_COUNT=str(len(repro.GIT_CONFIG) + 1))
    env[f"GIT_CONFIG_KEY_{len(repro.GIT_CONFIG)}"] = f"url.{work.as_uri()}/.insteadOf"
    env[f"GIT_CONFIG_VALUE_{len(repro.GIT_CONFIG)}"] = url

    def command(cwd, *args):
        return subprocess.check_output(args, cwd=cwd, env=env)

    def package(name, manifest, code):
        directory = work / name
        (directory / "src").mkdir(parents=True)
        (directory / "pion.toml").write_text(
            f'[package]\nname = "{name}"\nversion = "0.1.0"\n' + manifest)
        (directory / "src" / ("main.pion" if name == "app" else "lib.pion")).write_text(code)
        command(directory, "git", "init", "-q", "--template=")
        command(directory, "git", "remote", "add", "origin", url + name)
        return directory

    def commit(directory):
        command(directory, "git", "add", "-f", ".")
        command(directory, "git", "-c", "user.name=Test", "-c", "user.email=test@example.org",
                "commit", "-qm", "fixture")
        return command(directory, "git", "rev-parse", "HEAD").decode().strip()

    dep = package("answer", "", "pub fn value() -> Int { 41 }\n")
    rev = commit(dep)
    app = package("app", f'[dependencies]\nanswer = {{ git = "{url}answer", rev = "{rev}" }}\n'
                  '[link]\nc_sources = ["increment.c"]\n',
                  'import "answer"\nextern "C" fn increment(x : Int) -> Int = "increment"\n'
                  'pub fn main(world : World) -> Int { unsafe { increment(answer::value()) } }\n')
    c = app / "increment.c"
    c.write_text("int increment(int x) { return x + 1; }\n")
    command(app, pionc, "fetch")
    assert rev in (app / "pion.lock").read_text()
    base = commit(app)
    binary = work / "binary"
    command(app, pionc, "build", "--locked", "--offline", "--release", "-o", binary)
    manifest = repro.parse_manifest(command(app, pionc, "provenance", "--json", "--", binary))
    print(manifest["packages"])
    assert any(p["role"] == "dep" and p["source"]["rev"] == rev for p in manifest["packages"])
    original = repro.run

    applied = []

    def transport(argv, cwd, clean, capture=False):
        if argv[:2] == ["git", "apply"]:
            applied.append(argv[2])
        if argv[0] == "git" and "fetch" in argv:
            assert argv[-2].startswith(url)
            argv = argv[:-2] + [str(work / argv[-2].split("/")[-1]), argv[-1]]
            clean = dict(clean, GIT_ALLOW_PROTOCOL="file")
        return original(argv, cwd, clean, capture)

    def invoke(*args, error=None):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf), patch.object(repro, "run", transport):
            rc = repro.main([*args, "--json", "--pionc", pionc, "--allow-host", "example.org",
                             "--", str(binary)])
        print(buf.getvalue().strip())
        result = json.loads(buf.getvalue())
        if error:
            assert rc == 1 and result["status"] == "rejected" and result["error"] == error
        else:
            assert rc == 0
        return result

    for mode in ("l1", "l2"):
        assert invoke("--mode", mode)["status"] == "verified_" + mode

    c.write_text("int increment(int x) { return x + 2; }\n")
    diff = work / "change.diff"
    diff.write_bytes(command(app, "git", "diff"))
    # Independent patched binary in a third cache. Neither run executes the result.
    env["PION_CACHE_DIR"] = str(work / "independent")
    command(app, pionc, "fetch")
    expected = work / "updated"
    command(app, pionc, "build", "--locked", "--offline", "--release", "-o", expected)
    args = ["submit-patch", "--repo", url + "app", "--patch", str(diff), "--dry-run",
            "--name", "Test", "--email", "test@example.org", "--title", "Change increment"]
    with patch.object(repro.garden_patch, "post", side_effect=AssertionError("network in dry run")):
        report = invoke(*args, "--base-oid", base, "--expected-new-sha256", repro.digest(expected))
        invoke(*args, "--base-oid", "0"*40, error="root revision differs from --base-oid")
        invoke(*args, "--expected-new-sha256", "0"*64,
               error="patched artifact differs from --expected-new-sha256")
        # A link must be rejected before materializing the patched worktree.
        (app / "link").symlink_to("increment.c")
        command(app, "git", "add", ".")
        diff.write_bytes(command(app, "git", "diff", "--cached"))
        applied.clear()
        invoke(*args, error="staged Git symlink or submodule")
        assert applied == ["--cached"]
    assert report["status"] == "dry_run"
    old, new = report["change"]["before"], report["change"]["after"]
    assert old["layer1_sha256"] == new["layer1_sha256"]
    for field in ("tree_sha256", "manifest_sha256", "artifact_sha256"):
        assert old[field] != new[field]


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp).resolve(), str(Path(sys.argv[1]).resolve()))
