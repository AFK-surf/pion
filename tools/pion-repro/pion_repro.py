#!/usr/bin/env python3
"""Replay a pion-prov-v1 build. Treat manifests as untrusted until verified."""

import argparse
import copy
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import subprocess
import sys
import tempfile

import garden_patch

LIMIT = garden_patch.LIMIT
TARGETS = ("arm64_apple", "amd64_apple", "amd64_sysv", "amd64_win", "arm64_win",
           "arm64", "rv64", "ios_arm64", "ios_sim_arm64", "android_arm64",
           "android_x64", "ohos_arm64", "ohos_x64", "wasm32")
LINKERS = ("bfd", "lld", "mold", "ld64", "link", "lld-link", "elf_link_x64")
SHA = r"[0-9a-f]{64}"
REV = r"[0-9a-f]{40}|" + SHA
NAME = r"[A-Za-z0-9._-]+"
IMAGE = r"[a-z0-9][a-z0-9.-]*(?::[0-9]+)?(?:/[a-z0-9][a-z0-9._-]*)*(?::[\w.-]+)?@sha256:" + SHA
NOTICE = "Manifest is untrusted until verified. Reproducibility does not authenticate the publisher."


class Invalid(ValueError):
    pass


class Mismatch(Exception):
    pass


class CommandFailed(Mismatch):
    """Diagnostics may contain paths or credentials."""


def require(ok, field):
    if not ok:
        raise Invalid("invalid or missing " + field)


def match(value, pattern, field):
    require(isinstance(value, str) and re.fullmatch(pattern, value, re.ASCII), field)


def fields(obj, required):
    require(isinstance(obj, dict), "object")
    # A trailing ? marks an optional field in the canonical key order.
    keys = [key.rstrip("?") for key in required.split()
            if not key.endswith("?") or key[:-1] in obj]
    require(list(obj) == keys, "object fields")


def unique(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "duplicate JSON key")
    return result


def git_host(url):
    match(url, r"https://[A-Za-z0-9.-]+(?::[0-9]+)?/[A-Za-z0-9_./~+-]+", "url")
    host, path = url[8:].split("/", 1)
    hostname, sep, port = host.partition(":")
    require(all(label and not label.startswith("-") and not label.endswith("-")
                for label in hostname.split(".")), "url host")
    require(not sep or (len(port) <= 5 and 0 < int(port) <= 65535), "url port")
    require(all(p not in ("", ".", "..") for p in path.rstrip("/").split("/")), "url path")
    return host.lower()


def package(p):
    fields(p, "name role source tree_sha256")
    match(p["name"], NAME, "name")
    require(p["name"] not in (".", ".."), "name")
    match(p["tree_sha256"], SHA, "tree_sha256")
    require(p["role"] in ("root", "dep", "std"), "role")
    s = p["source"]
    require(isinstance(s, dict) and s.get("kind") in ("git", "std", "local"), "source")
    require((s["kind"] == "std") == (p["role"] == "std"), "std role")
    if s["kind"] == "git":
        fields(s, "kind url rev subdir")
    elif s["kind"] == "std":
        fields(s, "kind url? rev? subdir")
        require(s["subdir"] == "std/" + p["name"], "std subdir")
    else:
        fields(s, "kind subdir?")
        require("subdir" not in s or s["subdir"], "local subdir")
    if "rev" in s:
        match(s["rev"], REV, "rev")
    if "url" in s:
        git_host(s["url"])
    sub = s.get("subdir", "")
    require(isinstance(sub, str) and not re.search(r"[\\:|\x00-\x1f\x7f]", sub)
            and (not sub or all(part not in ("", ".", "..") for part in sub.split("/"))), "subdir")
    if s["kind"] == "git":
        return "|".join(("git", s["url"].rstrip("/"), s["rev"], sub, p["name"]))
    if s["kind"] == "std":
        return "std|" + p["name"]
    return "|".join(("path", sub or ".", p["name"], p["tree_sha256"], p["role"]))


def parse_manifest(data):
    # The CLI writes one LF after the canonical bytes.
    if data.endswith(b"\n"):
        data = data[:-1]
    require(len(data) <= LIMIT, "manifest size (maximum 1 MiB)")
    try:
        text = data.decode("utf-8")
        m = json.loads(text, object_pairs_hook=unique)
        canonical = json.dumps(m, ensure_ascii=False, separators=(",", ":"))
    except (ValueError, RecursionError) as exc:
        raise Invalid("invalid JSON") from exc
    require(canonical == text, "canonical JSON")
    fields(m, "schema target compiler build link layer1_sha256? packages")
    require(m["schema"] == "pion-prov-v1", "schema")
    require(m["target"] in TARGETS, "target")
    c = m["compiler"]
    fields(c, "id qbe_src_id git_rev")
    for key, pattern in [("id", f"v1:{SHA}:{SHA}"), ("qbe_src_id", SHA), ("git_rev", REV)]:
        if c.get(key) is not None:
            match(c[key], pattern, "compiler." + key)

    b = m["build"]
    fields(b, "profile release strip wasm_names no_direct_obj wasm_opt wasm_opt_ver? defines mver iosver sign_id")
    for key in ("release", "strip", "wasm_names", "no_direct_obj"):
        require(type(b[key]) is bool, key)
    require(b["profile"] == ("release" if b["release"] else "dev"), "profile")
    require(b["wasm_opt"] in ("disabled", "absent", "applied"), "wasm_opt")
    if "wasm_opt_ver" in b:
        require(b["wasm_opt"] == "applied", "wasm_opt_ver")
        match(b["wasm_opt_ver"], r"[0-9A-Za-z.+_-]{1,64}", "wasm_opt_ver")
    for key in ("mver", "iosver"):
        if b[key] is not None:
            match(b[key], r"[0-9]+(?:\.[0-9]+)*", key)
    if b["sign_id"] is not None:
        match(b["sign_id"], r"[A-Za-z0-9_.][A-Za-z0-9_.-]*", "sign_id")
    require(isinstance(b["defines"], dict), "defines")
    require(list(b["defines"]) == sorted(b["defines"]), "define order")
    for key, value in b["defines"].items():
        match(key, r"[A-Za-z_][A-Za-z0-9_]*", "define name")
        require(isinstance(value, str) and not re.search(r"[\x00-\x1f\x7f]", value), "define value")

    link = m["link"]
    fields(link, "linker_kind rt_sha256 env_image")
    wasm = m["target"] == "wasm32"
    if not wasm or link.get("linker_kind") is not None:
        require(link.get("linker_kind") in LINKERS, "linker_kind")
    if not wasm or link["rt_sha256"] is not None:
        match(link["rt_sha256"], SHA, "rt_sha256")
    if link["env_image"] is not None:
        match(link["env_image"], IMAGE, "env_image")
        require(".." not in link["env_image"], "env_image")
    if b["no_direct_obj"] or m["target"] in ("amd64_apple", "rv64"):
        require("layer1_sha256" not in m, "unexpected layer1_sha256")
    else:
        match(m.get("layer1_sha256"), SHA, "layer1_sha256")
    require(isinstance(m["packages"], list), "packages")
    identities = [package(p) for p in m["packages"]]
    require(identities == sorted(set(identities)), "package order or duplicate")
    require(sum(p["role"] == "root" for p in m["packages"]) == 1, "root count")
    root = next(p for p in m["packages"] if p["role"] == "root")
    require(b["sign_id"] != "pion.bin." + root["name"], "default sign_id")
    return m


def run(argv, cwd, env, capture=False):
    # Drain both pipes together. Keep only the diagnostic tail and enough
    # overlap to redact a define echoed across its left boundary.
    tail = 2048
    values = [os.fsencode(arg.partition("=")[2]) for flag, arg in zip(argv, argv[1:])
              if flag == "-D" and arg.partition("=")[2]]
    keep = tail + max(map(len, values), default=0)
    data = bytearray()
    errors = b""
    with subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                          stderr=subprocess.PIPE) as proc, selectors.DefaultSelector() as pipes:
        pipes.register(proc.stderr, selectors.EVENT_READ)
        if capture:
            pipes.register(proc.stdout, selectors.EVENT_READ)
        while pipes.get_map():
            for key, _ in pipes.select():
                chunk = os.read(key.fd, 65536)
                if not chunk:
                    pipes.unregister(key.fd)
                elif key.fileobj is proc.stderr:
                    errors = (errors + chunk)[-keep:]
                else:
                    data.extend(chunk)
                    if len(data) > LIMIT + 1:
                        proc.kill()
                        raise Invalid("command output exceeds 1 MiB")
        if proc.wait():
            for value in sorted(values, key=len, reverse=True):
                errors = errors.replace(value, b"*" * len(value))
            detail = re.sub(r"[\x00-\x1f\x7f]+", " ", errors[-tail:].decode("utf-8", "replace")).strip()
            raise CommandFailed(Path(argv[0]).name + " failed" + (": " + detail if detail else ""))
        return bytes(data) if capture else None


GIT_CONFIG = ("core.hooksPath=/dev/null", "core.fsmonitor=false", "core.symlinks=false",
              "http.followRedirects=false", "credential.helper=", "fetch.recurseSubmodules=false")


def checkout(source, directory, env):
    rev, url = source["rev"], source["url"]
    directory.mkdir(parents=True)
    git = ["git"]
    for setting in GIT_CONFIG:
        git.extend(["-c", setting])
    fmt = "sha256" if len(rev) == 64 else "sha1"
    run(git + ["init", "--quiet", "--template=", "--object-format=" + fmt, "--", "."],
        directory, env)
    run(git + ["config", "--local", "--", "remote.origin.url", url], directory, env)
    run(git + ["fetch", "--quiet", "--no-tags", "--depth=1", "--", url, rev], directory, env)
    # Use the requested object itself, never a moving ref or branch.
    run(git + ["checkout", "--quiet", "--detach", rev, "--"], directory, env)
    if run(git + ["rev-parse", "--verify", "HEAD"], directory, env, True).strip() != rev.encode():
        raise Mismatch("Git revision differs")


def local_sources(args, packages):
    paths = {}
    for mapping in args.map_local:
        name, sep, directory = mapping.partition("=")
        require(sep and directory and name not in paths, "--map-local NAME=DIR")
        paths[name] = Path(directory).resolve()
        require(paths[name].is_dir(), "--map-local directory")
    allowed = {host.lower() for host in args.allow_host}
    for p in packages:
        s = p["source"]
        if s["kind"] == "git":
            require(git_host(s["url"]) in allowed, "--allow-host for Git source")
        elif s["kind"] == "local":
            require(p["name"] in paths, "--map-local for " + ("local package" if args.action else p["name"]))
    return paths


def snapshot(src, dst):
    def ignore(directory, entries):
        for name in entries:
            if name != ".git" and (Path(directory) / name).is_symlink():
                raise Invalid("symlink in mapped package")
        return {".git"}

    require(src not in dst.parents, "temporary directory inside mapped package")
    shutil.copytree(src, dst, ignore=ignore)


def materialize(work, packages, paths, env):
    root = next(p for p in packages if p["role"] == "root")
    project = work / "src" / root["name"]
    source = root["source"]
    if source["kind"] == "local":
        snapshot(paths[root["name"]], project)
    else:
        checkout(source, project, env)
        project /= source["subdir"]

    # ws_load.pion reuses and seals a full checkout keyed by the locked OID
    # even under --offline. Never populate the caller's shared cache.
    for p in packages:
        s = p["source"]
        if s["kind"] == "git" and p is not root:
            co = work / "cache/git/checkouts" / s["rev"]
            if not co.exists():
                checkout(s, co, env)
                shutil.rmtree(co / ".git")
            yield p, co / s["subdir"]
        elif s["kind"] == "local" and p is not root:
            src = paths[p["name"]]
            dest = work / "src" / p["name"]
            if source["kind"] == "local" and paths[root["name"]] in src.parents:
                dest = project / src.relative_to(paths[root["name"]])
            else:
                snapshot(src, dest)
            yield p, dest
        elif p is root:
            yield p, project
        else:
            yield p, None  # std is resolved by the selected compiler


def environment(work):
    path = os.pathsep.join(d for d in os.get_exec_path() if os.path.isabs(d))
    env = dict(PATH=path, HOME=str(work), LC_ALL="C", PION_CACHE_DIR=str(work / "cache"),
               GIT_ALLOW_PROTOCOL="https", GIT_TERMINAL_PROMPT="0", GIT_CONFIG_NOSYSTEM="1",
               GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_COUNT=str(len(GIT_CONFIG)))
    for i, setting in enumerate(GIT_CONFIG):
        env[f"GIT_CONFIG_KEY_{i}"], env[f"GIT_CONFIG_VALUE_{i}"] = setting.split("=", 1)
    return env


def compiler(pionc, image, work, env):
    def call(*args, cwd=work, capture=True):
        client_env = env
        if image:
            cmd = ["docker", "run", "--rm", "--pull=never", "--network=none", "--read-only",
                   "--cap-drop=ALL", "--security-opt=no-new-privileges", "--tmpfs=/tmp",
                   "--user", f"{os.getuid()}:{os.getgid()}", "--workdir", str(cwd),
                   "--mount", f"type=bind,src={work},dst={work}", "--entrypoint=pionc"]
            for key in env:
                if key != "PATH":
                    cmd.extend(["--env", key])
            cmd.extend(["--", image])
            # Rootless daemon selection belongs to the Docker client alone.
            client_env = env.copy()
            for key in ("DOCKER_HOST", "XDG_RUNTIME_DIR"):
                if key in os.environ:
                    client_env[key] = os.environ[key]
        else:
            cmd = [pionc]
        return run(cmd + list(args), cwd, client_env, capture)
    return call


def rebuild(m, args, work, pionc, env):
    image = args.env_image
    if image is not None:
        require(image == m["link"]["env_image"], "--env-image must match link.env_image")
    paths = local_sources(args, m["packages"])
    dirs = list(materialize(work, m["packages"], paths, env))
    if image:
        env["PION_TOOLCHAIN_IMAGE"] = image
    call = compiler(pionc, image, work, env)
    std = None
    for p, directory in dirs:
        if directory is None:
            if std is None:
                std = Path(json.loads(call("doctor", "--json"))["std"]["path"])
                require(std.is_absolute(), "toolchain std path")
            directory = std / p["name"]
        actual = call("tree-hash", "--", str(directory)).strip()
        if actual != p["tree_sha256"].encode():
            raise Mismatch("package tree_sha256 differs" if args.action else "tree_sha256 differs for " + p["name"])
        if p["role"] == "root":
            project = directory

    return build(m, work, project, call, env), call


def build(m, work, project, call, env):
    b = m["build"]
    suffix = ".exe" if m["target"].endswith("_win") else ".wasm" if m["target"] == "wasm32" else ""
    out = work / ("result" + suffix)
    cmd = ["build", "--locked", "--offline", "--target", m["target"], "-o", str(out),
           "--release" if b["release"] else "--dev"]
    for key, flag in [("strip", "--strip"), ("wasm_names", "--wasm-names")]:
        if b[key]:
            cmd.append(flag)
    if b["wasm_opt"] == "disabled" and m["target"] == "wasm32":
        cmd.append("--no-wasm-opt")
    if b["sign_id"]:
        cmd.extend(["--sign-id", b["sign_id"]])
    for key, value in sorted(b["defines"].items()):
        cmd.extend(["-D", key + "=" + value])
    if b["no_direct_obj"]:
        env["PION_NO_DIRECT_OBJ"] = "1"
    for key, var in [("mver", "MACOSX_DEPLOYMENT_TARGET"), ("iosver", "PION_IOS_DEPLOYMENT_TARGET")]:
        if b[key]:
            env[var] = b[key]
    call(*cmd, cwd=project, capture=False)
    if not out.is_file() or out.is_symlink():
        raise Mismatch("missing build output")
    return out


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def trees(m):
    return sorted((p["role"], p["name"], p["tree_sha256"]) for p in m["packages"])


def verify(args, work, report):
    env = environment(work)
    pionc = shutil.which(args.pionc, path=env["PATH"]) or args.pionc
    if os.sep in pionc:
        pionc = os.path.abspath(pionc)
    expected = args.expected_sha256
    if expected is not None:
        match(expected, SHA, "--expected-sha256")
    if args.manifest:
        with args.manifest.open("rb") as f:
            m = parse_manifest(f.read(LIMIT + 2))
    else:
        path = args.binary.resolve()
        call = compiler(pionc, None, work, env)
        try:
            m = parse_manifest(call("provenance", "--json", "--", str(path)))
        except Mismatch as exc:
            detail = "" if args.action else f": {exc}"
            raise Invalid("cannot extract input provenance" + detail) from exc
        original = digest(path)
        if expected is not None and expected != original:
            raise Mismatch("input binary differs from --expected-sha256")
        expected = original
    for key in ("id", "qbe_src_id", "git_rev"):
        if m["compiler"].get(key) is None:
            report["warnings"].append("missing compiler." + key)
    if m["link"]["env_image"] and args.env_image is None:
        report["warnings"].append("manifest declares link.env_image but --env-image was not provided")
    l2 = args.mode != "l1"
    require(not l2 or expected is not None, "--expected-sha256 for manifest L2 (or select --mode l1)")
    if args.action and not l2 and args.manifest:
        require(expected is None, "detached digest needs L2")
    if not l2 and "layer1_sha256" not in m:
        return "unsupported_l1"
    if args.action == "submit-patch":
        source = root(m)["source"]
        garden_patch.check(source["kind"] == "git" and source["url"].removesuffix(".git") ==
                           args.repo.removesuffix(".git"), "root repository differs from --repo")
        garden_patch.check(args.base_oid is None or source["rev"] == args.base_oid,
                           "root revision differs from --base-oid")
        with args.patch.open("rb") as f:
            data = f.read(garden_patch.MAX_PAYLOAD + 1)
        garden_patch.check(data, "empty patch")
        # Git OIDs and SHA-256 digests have fixed widths. Size the input
        # before replay, then check again with the normalized diff.
        placeholder = "0" * 64
        change = dict(verification="verified_l2" if l2 else "verified_l1", base_oid=source["rev"],
                      result_tree_oid=source["rev"], patch_sha256=placeholder,
                      before=summary(m, expected), after=summary(m, placeholder))
        garden_patch.metadata(args, data, change, placeholder)
        (work / "input.diff").write_bytes(data)
    out, call = rebuild(m, args, work, pionc, env)
    status = compare(m, args, expected, l2, out, call, report)
    if args.action == "submit-patch" and status in ("verified_l1", "verified_l2"):
        report["verification"] = status
        data = prepare_patch(m, work, env, call, args.expected_new_sha256, change)
        report["change"] = change
        report.update(garden_patch.submit(args, data, change))
        return report["status"]
    return status


def compare(m, args, expected, l2, out, call, report):
    if l2:
        actual = digest(out)
        report["l2"] = {"expected": expected, "actual": actual}
        # The input can supply its own L1 digest. It can never excuse a
        # mismatch against the complete binary or an independent digest.
        if actual != expected:
            return "mismatch"
        if args.manifest and parse_manifest(call("provenance", "--json", "--", str(out))) != m:
            raise Mismatch("rebuilt provenance differs from supplied manifest")
        return "verified_l2"
    rebuilt = parse_manifest(call("provenance", "--json", "--", str(out)))
    if rebuilt["target"] != m["target"] or trees(rebuilt) != trees(m):
        raise Mismatch("rebuilt target or package trees differ")
    report["l1"] = {"expected": m["layer1_sha256"], "actual": rebuilt.get("layer1_sha256")}
    return "verified_l1" if rebuilt.get("layer1_sha256") == m["layer1_sha256"] else "mismatch"


def root(m):
    return next(p for p in m["packages"] if p["role"] == "root")


def summary(m, artifact):
    return dict(tree_sha256=root(m)["tree_sha256"], layer1_sha256=m.get("layer1_sha256"),
                manifest_sha256=hashlib.sha256(garden_patch.encode(m)).hexdigest(),
                artifact_sha256=artifact)


def prepare_patch(m, work, env, call, expected_new, change):
    pkg = root(m)
    source = pkg["source"]
    directory = work / "src" / pkg["name"]
    project = directory / source["subdir"]
    path = work / "input.diff"

    def git(*argv):
        try:
            return run(["git", *argv], directory, env, True)
        except CommandFailed as exc:
            op = "diff" if argv[0] == "-c" else argv[0]
            raise garden_patch.Rejected("patch Git operation failed: " + op) from exc
        except Invalid as exc:
            raise garden_patch.Rejected(str(exc)) from exc

    # Stage without writing through any patch-supplied link. Send only the
    # normalized diff against HEAD, stripping mail headers and trailing prose.
    git("apply", "--cached", "--whitespace=nowarn", "--", str(path))
    entries = git("ls-files", "-s", "-z").split(b"\0")
    garden_patch.check(all(entry.startswith((b"100644 ", b"100755 ")) for entry in entries if entry),
                       "staged Git symlink or submodule")
    tree = git("write-tree").decode().strip()
    match(tree, REV, "Git tree")
    patch = git("-c", "core.quotePath=false", "diff", "--cached", "--no-renames",
                "--no-ext-diff", "--no-textconv", "--full-index", "HEAD", "--")
    garden_patch.check(0 < len(patch) <= LIMIT and patch.startswith(b"diff --git a/")
                       and not re.search(rb"^(?:Binary files |diff --git [^a])", patch, re.M),
                       "expected a nonempty Git text patch")
    garden_patch.validate_text(patch)
    git("read-tree", "--reset", "-u", "HEAD")
    path.write_bytes(patch)
    git("apply", "--index", "--whitespace=nowarn", "--", str(path))
    garden_patch.check(git("write-tree").decode().strip() == tree, "normalized diff changed Git tree")
    git("diff-files", "--quiet")
    updated = copy.deepcopy(m)
    new_hash = call("tree-hash", "--", str(project)).decode().strip()
    match(new_hash, SHA, "updated tree")
    garden_patch.check(new_hash != pkg["tree_sha256"], "unchanged root inputs")
    root(updated)["tree_sha256"] = new_hash
    # Distinct output path, same locked inputs and compiler. Reject any
    # unexpected changes to the build recipe, toolchain or dependency graph.
    target = work / "patched"
    target.mkdir()
    out = build(m, target, project, call, env)
    actual = parse_manifest(call("provenance", "--json", "--", str(out)))
    if "layer1_sha256" in updated:
        updated["layer1_sha256"] = actual.get("layer1_sha256")
    garden_patch.check(actual == updated, "patched provenance differs")
    artifact = digest(out)
    garden_patch.check(artifact != change["before"]["artifact_sha256"], "unchanged artifact")
    if expected_new is not None:
        garden_patch.check(artifact == expected_new,
                           "patched artifact differs from --expected-new-sha256")
    change.update(result_tree_oid=tree, patch_sha256=hashlib.sha256(patch).hexdigest(),
                  after=summary(actual, artifact))
    return patch


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    action = argv.pop(0) if argv and argv[0] in ("submit-patch", "withdraw") else None
    cli = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    if action:
        cli.add_argument("--repo", required=True, help="HTTPS Garden repository matching the root origin")
        cli.add_argument("--receipt-file", type=Path, required=action == "withdraw")
    if action == "submit-patch":
        cli.add_argument("--patch", type=Path, required=True)
        cli.add_argument("--base-oid", help="also require this exact root commit")
        cli.add_argument("--expected-new-sha256", help="also require this patched binary digest")
        cli.add_argument("--title", required=True)
        cli.add_argument("--name", required=True)
        cli.add_argument("--email", required=True)
        cli.add_argument("--dry-run", action="store_true")
    if action != "withdraw":
        replay_options(cli)
    cli.add_argument("--json", action="store_true")
    args = cli.parse_args(argv)
    args.action = action
    report = {"notice": NOTICE, "warnings": []}
    try:
        if action:
            garden_patch.endpoint(args.repo)
            try:
                git_host(args.repo)
            except Invalid as exc:
                raise garden_patch.Rejected("invalid --repo URL") from exc
        if action == "withdraw":
            report.update(garden_patch.withdraw(args.repo, args.receipt_file))
            status = report["status"]
        else:
            if action:
                if not args.dry_run:
                    garden_patch.check(args.receipt_file, "--receipt-file is required")
                    garden_patch.check(not os.path.lexists(args.receipt_file),
                                       "--receipt-file already exists")
                    parent = args.receipt_file.parent
                    garden_patch.check(parent.is_dir() and os.access(parent, os.W_OK | os.X_OK),
                                       "--receipt-file requires a writable parent directory")
                garden_patch.check(not (args.binary or args.manifest).is_symlink(), "input symlink")
                garden_patch.check(not args.patch.is_symlink(), "patch symlink")
            with tempfile.TemporaryDirectory(prefix="pion-repro-") as tmp:
                status = verify(args, Path(tmp).resolve(), report)
    except garden_patch.Rejected as exc:
        status, report["error"] = "rejected", str(exc)
    except Invalid as exc:
        status, report["error"] = "rejected_invalid_manifest", str(exc)
    except Mismatch as exc:
        status = "mismatch"
        report["error"] = "replay command failed" if action and isinstance(exc, CommandFailed) else str(exc)
    except MemoryError:
        status, report["error"] = "rejected", "insufficient memory"
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError,
            http.client.HTTPException) as exc:
        status = "rejected" if action else "mismatch"
        report["error"] = "operation failed: " + type(exc).__name__
    report["status"] = status
    if args.json or action:
        print(json.dumps(report, sort_keys=True))
    else:
        print(NOTICE)
        for warning in report["warnings"]:
            print("warning:", warning)
        print(status, report.get("error", ""))
    return 0 if status in ("verified_l1", "verified_l2", "dry_run", "pending", "withdrawn") else 1


def replay_options(cli):
    source = cli.add_mutually_exclusive_group(required=True)
    source.add_argument("binary", nargs="?", type=Path)
    source.add_argument("--manifest", type=Path)
    cli.add_argument("--expected-sha256", help="independent digest of the complete binary")
    cli.add_argument("--pionc", default="pionc")
    cli.add_argument("--allow-host", action="append", default=[], metavar="HOST")
    cli.add_argument("--map-local", action="append", default=[], metavar="NAME=DIR")
    cli.add_argument("--mode", choices=["auto", "l2", "l1"], default="auto")
    cli.add_argument("--env-image", metavar="REF", help="trusted preloaded image matching link.env_image")


if __name__ == "__main__":
    raise SystemExit(main())
