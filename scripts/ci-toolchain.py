#!/usr/bin/env python3
"""Per-commit prebuilt toolchains: package this host's bootstrapped compiler and publish it.

`.github/workflows/ci.yml` runs this at the end of each platform's existing bootstrap job on a
push to `main` (no extra job or runner): it builds the `--release` pionc with the compiler the
job just bootstrapped, packages it with `scripts/package-release.sh` (same layout and
zero-environment self-check as the `v*` releases) and uploads

    pion-<full commit sha>-<platform>.tar.gz   (.zip on Windows)
    pion-<full commit sha>-<platform>.tar.gz.sha256

to the prerelease `ci-toolchains-<first hex digit of the sha>` of this repository, where
`.github/actions/setup-pion` (`mode: fetch`) finds them by `PION_REV` and platform alone:

    https://github.com/<owner>/<repo>/releases/download/ci-toolchains-<sha[0]>/<asset>

Best effort, not every commit: a `main` push that only touches `paths-ignore` files does not run
CI, a `main` run superseded in the shared concurrency group never runs, and a job that reaches
the step too late (START_BY) or fails it publishes nothing. Re-running that bootstrap job runs
the step again (first write wins). `setup-pion-ci.py status` shows what is published.

Rules the publisher keeps:
  * while an asset exists it is never replaced (first write wins): a rerun that built other
    bytes publishes nothing new, and the `.sha256` always describes the archive as published
    (the archive goes up first, its checksum second). Once pruned, a commit whose CI is re-run
    is published again from the same sources, possibly as other bytes (with its own checksum);
  * each (shard, platform) keeps its KEEP_PER_SHARD newest commits, by the creation time of each
    commit's first asset, except that the commit being published counts as the newest in its own
    run (a re-run of an old commit keeps it and prunes the oldest other commit instead);
  * an upload that is not `uploaded` is another run's work in progress until it is STALE_UPLOAD_S
    old; only then is it deleted and redone;
  * only a package setup-pion's fetch would accept goes up: before uploading, `run` checks the
    archive it just built with the fetch's own acceptance function (setup-pion-ci.py
    toolchain_package_check, executing tier: size and unpack limits, top-level directory,
    pion-package.json commit / platform / version, and the version and target the compiler it
    just built reports, against the same TOOLCHAIN_TARGETS table). It reports a publish done only
    after a fresh listing shows both assets uploaded and the published pair, read back
    anonymously with the fetch's bounded download (http_get: `.sha256` at most TOOLCHAIN_SHA_MAX
    bytes, archive at most TOOLCHAIN_MAX_ARCHIVE), passes the fetch's pair rule, its sha256 and
    the static tier of that function (identity only). It never executes anything it did not
    build itself: a read-back package, or one already published by an earlier run, is not run;
  * only a push to refs/heads/main publishes: no flag or variable publishes from any other
    event (PION_TOOLCHAIN_PUBLISH=off only turns publishing off);
  * provenance: `run` packages the checked-out HEAD (read from .git, no git process) and assumes
    the working tree is that commit's clean checkout, which the only publishing caller, `main`
    push CI right after actions/checkout, guarantees. A local `run --dry-run` makes no promise
    about where its working tree came from. There is no other entry point (no stand-alone
    package or publish of an existing archive);
  * the token is read once at start-up and removed from the environment before anything else
    runs; it is used only for HTTPS API / upload requests (plain HTTP only to a loopback test
    server), which never follow redirects; public assets are read anonymously; no child process
    (compiler, packaging) sees the token;
  * fail-open for the job: the CI step has `continue-on-error`, `run` does not start past
    START_BY seconds into the job, and a watchdog kills the process tree and exits at DEADLINE.

Usage (Python 3 stdlib only):
  run  --pionc P [--out-dir out] [--dist D] [--dry-run] [--keep N] [--rev SHA]
       gate, check what is already published, build --release + package + identity-check if
       needed, publish (a push to refs/heads/main only: there is no flag or variable that
       publishes from any other event; PION_TOOLCHAIN_PUBLISH=off only turns it off; --dry-run
       packages and stops). --rev, when given, must be HEAD.
"""

import argparse
import datetime
import hashlib
import http.client
import importlib.util
import json
import os
import platform as pyplatform
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RELEASE_PREFIX = "ci-toolchains-"
# Retention. GitHub allows at most 1000 assets per release, and every commit adds
# 5 platforms x 2 files (archive + .sha256) = 10 assets to the release of its shard.
# SHARDS releases, one per first hex digit of the sha (commits spread evenly over them), each
# keeping KEEP_PER_SHARD commits per platform: at most 48 x 10 = 480 assets per release (under
# half the limit), and 16 x 48 = 768 commits overall, i.e. about 15-25 days at 30-50 main
# commits a day. Pruning is per (shard, platform): shards and platforms never evict each other.
SHARDS = 16
KEEP_PER_SHARD = 48
# A non-`uploaded` asset younger than this is another run's upload in progress.
STALE_UPLOAD_S = 600
# Time budget of the CI step, in seconds after JOB_START_EPOCH (the job has `timeout-minutes: 3`,
# 180 s). After this step come only the 60 s check step and the job's post steps (checkout
# cleanup), which take up to ~10 s on Windows runners.
#   START_BY = 115: `run` does not start later. With the step's `timeout-minutes: 1` the runner's
#     own kill lands by 115 + 60 = 175 s even if this process were wedged.
#   DEADLINE = 160: the watchdog kills the process tree and exits 1 whatever the main thread is
#     blocked in, leaving 20 s for the remaining steps.
START_BY = 115
DEADLINE = 160
GRACE_S = 3  # after DEADLINE: kill the children, wait for them, exit (163 s < the job's 180 s)
PLATFORMS = ("darwin-arm64", "linux-arm64", "linux-x86_64", "windows-arm64", "windows-x86_64")
SHA_RE = re.compile(r"[0-9a-f]{40}")
ASSET_RE = re.compile(r"pion-([0-9a-f]{40})-([a-z0-9]+-[a-z0-9_]+)\.(?:tar\.gz|zip)(\.sha256)?")
TOKEN_ENV = ("GH_TOKEN", "GITHUB_TOKEN")
LOOPBACK = ("127.0.0.1", "::1", "localhost")
WIN = os.name == "nt"


class Fail(Exception):
    pass


class HttpStatus(Fail):
    def __init__(self, status, msg):
        super().__init__(msg)
        self.status = status


def log(msg):
    print(msg, flush=True)


def warn(title, msg):
    print(f"::warning title={title}::{msg}", flush=True)


def notice(title, msg):
    print(f"::notice title={title}::{msg}", flush=True)


def is_windows():
    ro = os.environ.get("RUNNER_OS", "")
    return ro.lower() == "windows" if ro else WIN


def host_platform():
    """Same spelling as scripts/package-release.sh (`<os>-<arch>`)."""
    osn = (os.environ.get("RUNNER_OS") or pyplatform.system()).lower()
    osn = {"macos": "darwin"}.get(osn, osn)
    arch = (os.environ.get("RUNNER_ARCH") or pyplatform.machine()).lower()
    arch = {"x64": "x86_64", "amd64": "x86_64", "aarch64": "arm64"}.get(arch, arch)
    return f"{osn}-{arch}"


def release_tag(rev):
    """`ci-toolchains-<first hex digit>`: setup-pion-ci.py derives the same name from PION_REV."""
    assert SHARDS == 16  # one shard per hex digit
    return RELEASE_PREFIX + rev[0]


def asset_names(rev, plat):
    ext = ".zip" if plat.startswith("windows-") else ".tar.gz"
    archive = f"pion-{rev}-{plat}{ext}"
    return archive, archive + ".sha256"


def head_rev(root=None):
    """The commit checked out in `root` (default: this repository), read from its .git without
    running git (Windows runners have none on PATH): `.git` is the git directory or a file
    `gitdir: <path>` (a worktree); HEAD is a SHA (actions/checkout's detached HEAD) or
    `ref: <name>`, looked up in the git directory, then its `commondir`, then `packed-refs`.
    Anything unreadable or not a full SHA fails: no package without a known commit."""
    root = root or ROOT

    def read(path, limit=1 << 20):
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                return f.read(limit)
        except OSError:
            return None

    dotgit = os.path.join(root, ".git")
    if os.path.isdir(dotgit):
        gitdir = dotgit
    else:
        txt = read(dotgit, 4096)
        m = re.fullmatch(r"gitdir: *(.+?)\s*", txt or "")
        if not m:
            raise Fail(f"no checkout to read HEAD from: {dotgit} is neither a git directory nor a `gitdir:` file")
        gitdir = m.group(1) if os.path.isabs(m.group(1)) else os.path.join(root, m.group(1))
    head = (read(os.path.join(gitdir, "HEAD"), 4096) or "").strip()
    if SHA_RE.fullmatch(head.lower()):
        return head.lower()
    m = re.fullmatch(r"ref: *(refs/\S+)", head)
    if not m:
        raise Fail(f"cannot read the checked-out commit: {os.path.join(gitdir, 'HEAD')} holds {head[:80]!r}")
    ref = m.group(1)
    common = (read(os.path.join(gitdir, "commondir"), 4096) or "").strip()
    dirs = [gitdir] + ([common if os.path.isabs(common) else os.path.join(gitdir, common)] if common else [])
    for d in dirs:
        val = read(os.path.join(d, *ref.split("/")), 4096)
        if val is None:
            continue
        val = val.strip().lower()
        if not SHA_RE.fullmatch(val):  # e.g. a nested symbolic ref: not followed, refused
            raise Fail(f"cannot read the checked-out commit: {os.path.join(d, ref)} holds {val[:80]!r}, not a commit SHA")
        return val
    for d in dirs:
        for line in (read(os.path.join(d, "packed-refs")) or "").splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[1] == ref and SHA_RE.fullmatch(parts[0].lower()):
                return parts[0].lower()
    raise Fail(f"cannot read the checked-out commit: {ref} (HEAD of {gitdir}) is in no loose ref or packed-refs")


def build_rev(a):
    """The commit `run` builds and names a package after: always the checked-out HEAD.
    `--rev` and GITHUB_SHA, when given, are assertions about it: a mismatch fails before
    anything is built (a package must never carry another commit's name or pion-package.json)."""
    head = head_rev()
    for what, want in (("--rev", (a.rev or "").lower()), ("GITHUB_SHA", os.environ.get("GITHUB_SHA", "").strip().lower())):
        if want and want != head:
            raise Fail(f"{what} {want} is not the checked-out commit {head}: not packaging")
    return head


def parse_time(s):
    return datetime.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc).timestamp()


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def sh_path(p):
    """A path for MSYS2 `sh` (forward slashes); native paths elsewhere."""
    return p.replace("\\", "/") if is_windows() else p


def child_env(extra=None):
    """The environment of every child process: never the publishing token."""
    e = {k: v for k, v in os.environ.items() if k not in TOKEN_ENV}
    e.update(extra or {})
    return e


# ---------------------------------------------------------------------------
# Child processes and the watchdog
# ---------------------------------------------------------------------------

def _setup_pion():
    """The process helpers live in the action's script (one implementation for both)."""
    spec = importlib.util.spec_from_file_location(
        "setup_pion_ci", os.path.join(ROOT, ".github", "actions", "setup-pion", "setup-pion-ci.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_SP = _setup_pion()
kill_tree, release_job = _SP.kill_tree, _SP.release_job


def spawn(argv, **kw):
    """Start a child (setup-pion-ci.py popen_group: own process group / Windows job object) and
    register it with the watchdog in one step (ChildGuard.spawn); a child that cannot be started
    that way is a publish failure."""
    try:
        return guard().spawn(argv, **kw)
    except OSError as e:
        raise Fail(f"cannot start {os.path.basename(str(argv[0]))}: {e}")


WATCHDOG = None  # set by start_watchdog: setup-pion-ci.py's Watchdog (one implementation for both)


def guard():
    return WATCHDOG.guard if WATCHDOG is not None else _SP._LOOSE


def start_watchdog(deadline_epoch, what):
    """At `deadline_epoch` (wall clock): warn, kill every child tree (started and registered
    atomically by the watchdog's ChildGuard) and exit 1 within GRACE_S, whatever the main thread
    is blocked in (a build, a trickling upload)."""
    global WATCHDOG

    def expire():
        warn("toolchain publish failed", f"{what}: stopped by the watchdog at its deadline "
             "(downstream fetches of this commit miss and bootstrap from source)")

    WATCHDOG = _SP.Watchdog(expire, 1, grace_s=GRACE_S)
    WATCHDOG.arm(deadline_epoch - time.time())


def run_step(label, argv, cap, **kw):
    t0 = time.time()
    p = spawn(argv, **kw)
    try:
        p.wait(timeout=cap)
    except subprocess.TimeoutExpired:
        kill_tree(p)
        raise Fail(f"{label}: timed out after {time.time() - t0:.0f}s")
    finally:
        guard().done(p)
        release_job(p)
    if p.returncode != 0:
        raise Fail(f"{label}: exit {p.returncode}")
    log(f"[TIME] {label}: {time.time() - t0:.1f}s")


def capture(argv, cap):
    p = spawn(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=child_env())
    try:
        out, _ = p.communicate(timeout=cap)
    except subprocess.TimeoutExpired:
        kill_tree(p)
        raise Fail(f"{argv[0]} {argv[1:]}: timed out")
    finally:
        guard().done(p)
        release_job(p)
    return p.returncode, out.decode("utf-8", "replace")


# ---------------------------------------------------------------------------
# package
# ---------------------------------------------------------------------------

def build_package(a):
    rev = build_rev(a)
    plat = host_platform()
    if plat not in PLATFORMS:
        raise Fail(f"no published toolchain for platform {plat}")
    exe = ".exe" if is_windows() else ""
    out_dir = os.path.abspath(a.out_dir)
    pionc = os.path.abspath(a.pionc)
    for need in (pionc, os.path.join(out_dir, "qbe" + exe), os.path.join(out_dir, "libpionrt.a"), os.path.join(out_dir, "libpionrt_cli.a")):
        if not os.path.isfile(need):
            raise Fail(f"missing bootstrap output {need}")
    release = os.path.join(out_dir, "pionc_release" + exe)
    work = tempfile.mkdtemp(prefix="pion-ci-toolchain-")
    try:
        # The step of scripts/build-release.sh that the bootstrap did not do: this tree's
        # fixed-point compiler builds the `--release` pionc (stage 1 == the bootstrapped compiler).
        e = child_env({
            "PION_QBE": os.path.join(out_dir, "qbe" + exe),
            "PION_RT_LIB": os.path.join(out_dir, "libpionrt_cli.a"),
            "PION_CACHE_DIR": os.path.join(work, "cas_rel"),
        })
        for k in ("PION_TARGET", "PION_SRC", "PION_REGISTRY"):
            e.pop(k, None)
        run_step("pionc --release build", [pionc, "build", "--release", "-o", release, "compiler/src/core", "compiler/src/cli"],
                 120, cwd=ROOT, env=e)
        rc, out = capture([release, "--version", "--json"], 30)
        m = re.search(r'"version"\s*:\s*"(\d+\.\d+\.\d+)', out)
        if rc != 0 or not m:
            raise Fail(f"pionc_release --version --json: exit {rc}: {out.strip()[:200]}")
        # X.Y.Z-g<sha12>: package-release.sh checks X.Y.Z against `pionc --version`.
        version = f"{m.group(1)}-g{rev[:12]}"
        stage = os.path.join(work, "dist")
        pe = child_env({
            "PION_VERSION": version,
            "PION_PACKAGE_COMMIT": rev,  # pion-package.json: what setup-pion's fetch checks
            "PIONC": sh_path(release),
            "PION_QBE": sh_path(os.path.join(out_dir, "qbe" + exe)),
            "PION_RT_LIB": sh_path(os.path.join(out_dir, "libpionrt.a")),
        })
        for k in ("PION_TARGET", "PION_SRC", "PION_REGISTRY"):
            pe.pop(k, None)
        if plat == "windows-x86_64":
            pe["PION_REQUIRE_DLL_CHECK"] = "1"  # MinGW objdump is in the UCRT64 gcc package
        run_step("package-release.sh (package + zero-env self-check)",
                 ["sh", sh_path(os.path.join(ROOT, "scripts", "package-release.sh")), sh_path(stage)], 120, cwd=ROOT, env=pe)
        ext = ".zip" if plat.startswith("windows-") else ".tar.gz"
        made = os.path.join(stage, f"pion-{version}-{plat}{ext}")
        if not os.path.isfile(made):
            raise Fail(f"package-release.sh did not produce {made} (have {sorted(os.listdir(stage))})")
        archive, sha_name = asset_names(rev, plat)
        dist = os.path.abspath(a.dist)
        os.makedirs(dist, exist_ok=True)
        for f in os.listdir(dist):
            if ASSET_RE.fullmatch(f):
                os.unlink(os.path.join(dist, f))
        shutil.move(made, os.path.join(dist, archive))
        digest = sha256_file(os.path.join(dist, archive))
        with open(os.path.join(dist, sha_name), "w", encoding="ascii", newline="\n") as f:
            f.write(f"{digest}  {archive}\n")
        why = identity_problem(os.path.join(dist, archive), rev, plat, execute=True)
        if why:
            raise Fail(f"the package built for {rev} {plat} would be refused by setup-pion's fetch: {why}")
        log(f"packaged {archive} ({os.path.getsize(os.path.join(dist, archive))} bytes, sha256 {digest}; identity checked)")
        return rev, plat
    finally:
        _SP.remove_tree(work, "publisher work directory")


def identity_problem(archive, rev, plat, execute):
    """Why setup-pion's fetch would refuse `archive` as `rev`'s package for `plat`, or "": the
    fetch's own acceptance function (setup-pion-ci.py toolchain_package_check), not a second
    implementation. `execute` (only for the package this run just built): tier `version`, which
    also runs its compiler for the version and target it reports (package-release.sh already
    built and ran a hello with it). Otherwise tier `static`: size, unpack limits, directory and
    pion-package.json identity, executing nothing (bytes read back from a public URL are never
    run in a job holding a write token)."""
    work = tempfile.mkdtemp(prefix="pion-ci-identity-")
    try:
        kind, why, _ = _SP.toolchain_package_check(archive, rev, plat, "version" if execute else "static", 30, os.path.join(work, "x"),
                                                guard=guard())
        return f"{kind}: {why}" if kind else ""
    except Exception as e:  # anything unexpected is a refusal too, never an upload
        return f"cannot check it: {e.__class__.__name__}: {e}"
    finally:
        _SP.remove_tree(work, "publisher work directory")


# ---------------------------------------------------------------------------
# publish (GitHub REST API with the job's GITHUB_TOKEN; no other credential)
# ---------------------------------------------------------------------------

class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Requests carrying the token never follow a redirect (urllib would copy Authorization to
    whatever host the Location names)."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


AUTH_OPENER = urllib.request.build_opener(NoRedirect)


def public_get(url, timeout, max_bytes, sink=None):
    """Anonymous GET of a public asset with the fetch's own bounded download (setup-pion-ci.py
    http_get: HTTPS, plain HTTP only to loopback, on the first URL and every redirect; at most
    `max_bytes`, streamed to `sink` when given; a short read is an error). Returns (bytes or
    None, sha256 hex)."""
    try:
        return _SP.http_get(url, time.monotonic() + timeout, max_bytes, sink=sink)
    except _SP.ToolchainMiss as e:
        raise Fail(f"GET {url}: {e.reason}")


class _Discard:
    def write(self, b):
        pass


class GitHub:
    def __init__(self, api, repo, token):
        self.api = api.rstrip("/")
        self.repo = repo
        self.token = token
        self.calls = 0
        host = urllib.parse.urlparse(self.api).netloc
        # The only hosts the token goes to: the API, and its uploads host.
        self.hosts = {host} | ({"uploads." + host[4:]} if host.startswith("api.") else set())

    def request(self, method, url, body=None, ctype="application/json", ok=(200, 201, 204)):
        if not url.startswith("http"):
            url = f"{self.api}/repos/{self.repo}{url}"
        u = urllib.parse.urlparse(url)
        if u.netloc not in self.hosts or not (u.scheme == "https" or (u.scheme == "http" and u.hostname in LOOPBACK)):
            raise Fail(f"refusing to send the token to {url} (HTTPS to {sorted(self.hosts)} only; plain HTTP only to loopback)")
        data = None
        headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {self.token}",
            "User-Agent": "pion-ci-toolchain",
            "X-GitHub-Api-Version": "2022-11-28",
        }
        if body is not None:
            data = body if isinstance(body, bytes) else json.dumps(body).encode()
            headers["Content-Type"] = ctype
        req = urllib.request.Request(url, data=data, method=method, headers=headers)
        self.calls += 1
        try:
            with AUTH_OPENER.open(req, timeout=60 if isinstance(body, bytes) else 15) as r:
                payload, status = r.read(), r.status
        except urllib.error.HTTPError as e:
            status, payload = e.code, e.read()
        except (urllib.error.URLError, OSError, http.client.HTTPException) as e:
            raise Fail(f"{method} {url}: {e.__class__.__name__}: {e}")
        if status not in ok:
            raise HttpStatus(status, f"{method} {url}: HTTP {status}: {payload[:300]!r}")
        return json.loads(payload) if payload.strip() else None


def get_release(gh, rev):
    try:
        return gh.request("GET", f"/releases/tags/{release_tag(rev)}")
    except HttpStatus as e:
        if e.status == 404:
            return None
        raise


def ensure_release(gh, rev):
    rel = get_release(gh, rev)
    if rel is not None:
        return rel
    tag = release_tag(rev)
    body = {
        "tag_name": tag,
        "target_commitish": rev,
        "name": f"Prebuilt toolchains of main commits {rev[0]}* (CI)",
        "body": (
            "Not a release. `main` CI uploads the toolchain each bootstrap job built, as "
            "`pion-<full commit sha>-<platform>.tar.gz|zip` + `.sha256`, for "
            "`.github/actions/setup-pion` (`mode: fetch`), in the release `ci-toolchains-<first hex digit of "
            f"the sha>`. Each platform keeps its newest {KEEP_PER_SHARD} commits per release; an asset is never "
            "replaced once uploaded. Releases are the `v*` tags."
        ),
        "prerelease": True,
        "draft": False,
        "make_latest": "false",
    }
    try:
        rel = gh.request("POST", "/releases", body)
        log(f"created release {tag} (id {rel['id']})")
        return rel
    except HttpStatus as e:
        if e.status != 422:  # another platform's job created it first
            raise
    rel = get_release(gh, rev)
    if rel is None:
        if tag_exists(gh, tag):
            raise Fail(f"release `{tag}` is missing but its tag still exists: re-create the release for that tag "
                       "(GitHub refuses to create it over the existing tag; every package of this shard is unreachable "
                       "until then). This is not an upload failure")
        raise Fail(f"release {tag} neither created nor found")
    return rel


def tag_exists(gh, tag):
    try:
        gh.request("GET", f"/git/ref/tags/{tag}")
        return True
    except HttpStatus as e:
        if e.status == 404:
            return False
        raise


def list_assets(gh, rel):
    if rel is None:
        return {}
    out = {}
    page = 1
    while True:
        batch = gh.request("GET", f"/releases/{rel['id']}/assets?per_page=100&page={page}")
        for x in batch:
            out[x["name"]] = x
        if len(batch) < 100:
            return out
        page += 1


def bucket(assets, plat):
    """{sha: [assets]} of `plat` in one shard release."""
    by_sha = {}
    for x in assets.values():
        m = ASSET_RE.fullmatch(x["name"])
        if m and m.group(2) == plat:
            by_sha.setdefault(m.group(1), []).append(x)
    return by_sha


def age(x):
    return time.time() - parse_time(x["created_at"])


def evaluate(gh, rev, plat):
    """(release, assets, state): `verify` (archive published: nothing to build), `build` or
    `busy:<why>`."""
    rel = get_release(gh, rev)
    assets = list_assets(gh, rel)
    archive, sha_name = asset_names(rev, plat)
    for name in (archive, sha_name):
        x = assets.get(name)
        if x is not None and x.get("state") != "uploaded" and age(x) < STALE_UPLOAD_S:
            return rel, assets, f"busy:{name} is being uploaded by another run ({age(x):.0f}s ago)"
    arc = assets.get(archive)
    if arc is not None and arc.get("state") == "uploaded":
        return rel, assets, "verify"
    return rel, assets, "build"


def upload(gh, rel, path, name, ctype):
    base = rel["upload_url"].split("{", 1)[0]
    with open(path, "rb") as f:
        data = f.read()
    asset = gh.request("POST", f"{base}?name={urllib.parse.quote(name)}", data, ctype=ctype)
    log(f"uploaded {name} ({len(data)} bytes)")
    return asset


def checked_published_archive(asset, archive, rev, plat):
    """The sha256 of an archive already published (by an earlier or concurrent run) whose
    checksum is missing, read back anonymously with the fetch's bounded download, after the static
    tier of the fetch's acceptance function accepts it (nothing in it is executed). A checksum is
    never published for an archive a fetch would refuse."""
    work = tempfile.mkdtemp(prefix="pion-ci-verify-")
    try:
        path = os.path.join(work, archive)
        with open(path, "wb") as f:
            _, got = public_get(asset["browser_download_url"], 60, _SP.TOOLCHAIN_MAX_ARCHIVE, sink=f)
        d = asset.get("digest") or ""
        if d.startswith("sha256:") and d[7:] != got:
            raise Fail(f"the published {archive} reads back as sha256 {got}, but GitHub lists {d[7:]}")
        why = identity_problem(path, rev, plat, execute=False)
        if why:
            raise Fail(f"the published {archive} would be refused by setup-pion's fetch: {why}; not publishing a checksum for it")
        return got
    finally:
        _SP.remove_tree(work, "publisher work directory")


def publish(gh, rel, assets, rev, plat, dist, keep):
    """Upload what is missing (first write wins) and prune; `dist` may be None when the archive is
    already published."""
    t0 = time.time()
    archive, sha_name = asset_names(rev, plat)
    rel = rel or ensure_release(gh, rev)

    def usable(name):
        x = assets.get(name)
        if x is None or x.get("state") == "uploaded":
            return x
        if age(x) < STALE_UPLOAD_S:
            raise Fail(f"{name} is being uploaded by another run ({age(x):.0f}s ago)")
        # An upload that never finished (older than STALE_UPLOAD_S) is never served: redo it.
        gh.request("DELETE", f"/releases/assets/{x['id']}", ok=(204, 404))
        log(f"deleted the stale incomplete upload of {name} (state {x.get('state')}, {age(x):.0f}s old)")
        assets.pop(name)
        return None

    arc = usable(archive)
    local_sha = None  # set only when the published archive is this run's own upload
    if arc is None:
        if dist is None:
            raise Fail(f"{archive} is not published and there is nothing to upload")
        try:
            arc = upload(gh, rel, os.path.join(dist, archive), archive,
                         "application/zip" if archive.endswith(".zip") else "application/gzip")
            assets[archive] = arc
            local_sha = sha256_file(os.path.join(dist, archive))
        except HttpStatus as e:
            if e.status != 422:  # 422: a concurrent run of the same commit uploaded it first
                raise
            assets.update(list_assets(gh, rel))
            arc = assets.get(archive)
            if arc is None or arc.get("state") != "uploaded":
                raise
            log(f"{archive} was published concurrently (first write wins); not replacing it")
    else:
        log(f"{archive} is already published (first write wins); not replacing it")
    have = usable(sha_name)
    if local_sha is not None:
        want = local_sha
    elif have is None:
        want = checked_published_archive(arc, archive, rev, plat)
    else:
        want = None  # both published: verify_published checks the pair, the bytes and the identity
    if have is None:
        tmp_dir = tempfile.mkdtemp(prefix="pion-ci-sha-")
        tmp = os.path.join(tmp_dir, sha_name)
        with open(tmp, "w", encoding="ascii", newline="\n") as f:
            f.write(f"{want}  {archive}\n")
        try:
            assets[sha_name] = upload(gh, rel, tmp, sha_name, "text/plain")
        except HttpStatus as e:
            if e.status != 422:  # 422: another run uploaded it first (verify_published checks it)
                raise
            log(f"{sha_name} was published concurrently (first write wins); checking it")
        finally:
            _SP.remove_tree(tmp_dir, "publisher work directory")
    else:
        log(f"{sha_name} is already published (first write wins); checking it")
    verify_published(gh, rel, assets, archive, sha_name, want)
    # The listing verify_published took: every API call counts against the repository's
    # GITHUB_TOKEN budget of 1000 requests per hour.
    pruned = prune(gh, assets, plat, keep, rev)
    log(f"publish done in {time.time() - t0:.1f}s ({gh.calls} API calls, pruned {pruned} assets): "
        f"https://github.com/{gh.repo}/releases/download/{release_tag(rev)}/{archive}")


def verify_published(gh, rel, assets, archive, sha_name, digest):
    """Before reporting success: a fresh listing has both assets `uploaded`, and the published
    pair passes the fetch's own rule (setup-pion-ci.py toolchain_pair_problem: the `.sha256` is one
    line naming `archive` with the archive's digest `digest`). Anything else is a failure: a
    downstream fetch would refuse this pair."""
    assets.clear()
    assets.update(list_assets(gh, rel))
    for name in (archive, sha_name):
        x = assets.get(name)
        if x is None or x.get("state") != "uploaded":
            raise Fail(f"{name} is not published as uploaded (state {x and x.get('state')}): downstream fetches would miss")
    body, _ = public_get(assets[sha_name]["browser_download_url"], 30, _SP.TOOLCHAIN_SHA_MAX)
    kind, why = _SP.toolchain_pair_problem(archive, body, digest)
    if kind:
        raise Fail(f"the published pair would be refused by setup-pion's fetch ({kind}): {why}")
    if digest is None:  # both were already published: the archive must match its published checksum
        digest = _SP.parse_sha_line(body, archive)
    # The published archive itself, as a fetch downloads it: its bytes and its identity.
    work = tempfile.mkdtemp(prefix="pion-ci-verify-")
    try:
        path = os.path.join(work, archive)
        with open(path, "wb") as f:
            _, got = public_get(assets[archive]["browser_download_url"], 60, _SP.TOOLCHAIN_MAX_ARCHIVE, sink=f)
        if got != digest:
            raise Fail(f"the published {archive} has sha256 {got}, not {digest}")
        m = ASSET_RE.fullmatch(archive)
        why = identity_problem(path, m.group(1), m.group(2), execute=False)
        if why:
            raise Fail(f"the published {archive} would be refused by setup-pion's fetch: {why}")
    finally:
        _SP.remove_tree(work, "publisher work directory")
    log(f"verified {archive} + {sha_name} as setup-pion's fetch checks them (pair, bytes, identity)")


def prune(gh, assets, plat, keep, rev):
    """Keep the newest `keep` commits of `plat` in this shard, newest by the creation time of each
    commit's first asset; `rev` (this run's) always stays. The `.sha256` goes first: a fetch racing
    the prune then misses on its first request."""
    by_sha = bucket(assets, plat)
    order = sorted(by_sha, key=lambda s: (s == rev, min(parse_time(x["created_at"]) for x in by_sha[s])), reverse=True)
    n = 0
    for s in order[keep:]:
        for x in sorted(by_sha[s], key=lambda x: not x["name"].endswith(".sha256")):
            gh.request("DELETE", f"/releases/assets/{x['id']}", ok=(204, 404))
            assets.pop(x["name"], None)
            n += 1
    return n


TOKEN = ""  # set by take_token() at start-up


def take_token():
    """Read the token once and drop it from this process's environment before anything else runs
    (reading HEAD, the compiler, packaging): no child process can inherit it."""
    global TOKEN
    for k in TOKEN_ENV:
        TOKEN = TOKEN or os.environ.get(k, "")
        os.environ.pop(k, None)


def github_from_env(a):
    token = TOKEN
    repo = a.repo or os.environ.get("GITHUB_REPOSITORY", "")
    if not token or not repo:
        raise Fail("GH_TOKEN/GITHUB_TOKEN and --repo/GITHUB_REPOSITORY are required to publish")
    return GitHub(a.api or os.environ.get("GITHUB_API_URL") or "https://api.github.com", repo, token)


# ---------------------------------------------------------------------------
# run (the CI entry point)
# ---------------------------------------------------------------------------

def gate(a):
    """Why `run` must not publish, or ""."""
    if a.dry_run:
        return "--dry-run"
    if os.environ.get("PION_TOOLCHAIN_PUBLISH", "").strip().lower() == "off":
        return "PION_TOOLCHAIN_PUBLISH=off"
    ev, ref = os.environ.get("GITHUB_EVENT_NAME", ""), os.environ.get("GITHUB_REF", "")
    if ev != "push" or ref != "refs/heads/main":
        return f"event {ev or '<none>'} on {ref or '<none>'} (only a push to refs/heads/main publishes)"
    return ""


def cmd_run(a):
    start = os.environ.get("JOB_START_EPOCH", "").strip()
    start = int(start) if re.fullmatch(r"\d+", start) else None
    if start is not None and time.time() - start > a.start_by:
        warn("toolchain publish skipped",
             f"the job is {time.time() - start:.0f}s in (> {a.start_by}s): not starting the per-commit toolchain build")
        return 1
    why_not = gate(a)
    if why_not and not a.dry_run:
        log(f"not publishing: {why_not}")
        return 0
    rev = build_rev(a)
    plat = host_platform()
    start_watchdog((start + a.deadline_s) if start is not None else time.time() + 55, f"toolchain {rev[:12]} {plat}")
    if a.dry_run:
        build_package(a)
        log("dry run: packaged and self-checked, not published")
        return 0
    gh = github_from_env(a)
    rel, assets, state = evaluate(gh, rev, plat)
    if state.startswith("busy:"):
        notice("toolchain not published", state.split(":", 1)[1])
        return 0
    dist = None
    if state == "build":
        build_package(a)
        dist = os.path.abspath(a.dist)
    else:
        log(f"{asset_names(rev, plat)[0]} is already published: not building it again")
    publish(gh, rel, assets, rev, plat, dist, a.keep)
    return 0


def main(argv):
    take_token()
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("run")
    s.add_argument("--dist", default=os.path.join(os.environ["RUNNER_TEMP"], "pion-ci-toolchain") if os.environ.get("RUNNER_TEMP") else os.path.join(ROOT, "out", "ci-toolchain"))
    s.add_argument("--rev", default="", help="an assertion: must be the checked-out HEAD")
    s.add_argument("--keep", type=int, default=KEEP_PER_SHARD)
    s.add_argument("--repo", default="")
    s.add_argument("--api", default="")
    s.add_argument("--pionc", required=True)
    s.add_argument("--out-dir", default=os.path.join(ROOT, "out"))
    s.add_argument("--dry-run", action="store_true")
    s.add_argument("--start-by", type=int, default=START_BY, help="skip when the job is older than this (s)")
    s.add_argument("--deadline-s", type=int, default=DEADLINE, help="watchdog exit this long after JOB_START_EPOCH")
    a = p.parse_args(argv)
    if a.rev and not SHA_RE.fullmatch(a.rev):
        print(f"error: --rev must be a full 40-hex SHA, got {a.rev!r}", file=sys.stderr)
        return 2
    if a.keep < 1:
        print("error: --keep must be >= 1", file=sys.stderr)
        return 2
    try:
        rc = cmd_run(a)
    except Fail as e:
        warn("toolchain publish failed", f"{e} (downstream fetches of this commit miss and bootstrap from source)")
        rc = 1
    # Whoever claims first wins: if the watchdog already fired, it is reporting and exiting the
    # process with 1; this thread must not race it to a different exit code.
    if WATCHDOG is not None and not WATCHDOG.claim():
        time.sleep(60)
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
