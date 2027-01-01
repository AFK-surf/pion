#!/usr/bin/env python3
"""Per-commit prebuilt toolchains: package each platform's bootstrapped compiler, publish them.

In `.github/workflows/ci.yml`, the main queue stages packages for a later main push.
Only that push can publish. Its read-only discover-reuse step selects the successful
same-workflow queue run of this commit whenever every main cache is present, returning
whichever platforms have a valid staged package (none needed with publishing off). On a
partial hit the push skips E2E/parity and every reused platform's bootstrap, re-running
only the missing platforms' bootstraps and publishing the combined set; on a cache or
queue-run miss the push runs the full main path.

  stage    in each platform's existing bootstrap job, which is read-only (`contents: read`, no
           token): build the `--release` pionc with the compiler the job just bootstrapped,
           package it with `scripts/package-release.sh` (same layout and zero-environment
           self-check as the `v*` releases), check it with setup-pion's own acceptance function
           (executing tier: the compiler it just built must report the package's version and the
           platform's target), and leave

               pion-<full commit sha>-<platform>.tar.gz   (.zip on Windows)
               pion-<full commit sha>-<platform>.tar.gz.sha256

           in --dist, which the job uploads as a one-day artifact `toolchain-<platform>`;
  publish  in `toolchain-publish`, the workflow's only job with write access, which needs the
           five bootstrap jobs and independently verifies any queue run it reuses. It takes each
           platform's package by artifact ID (PION_TOOLCHAIN_ARTIFACT_<PLATFORM>), checks the
           artifact (verified run and commit, its exact name, the server's digest of the bytes
           fetched without the token), reads the two expected ZIP entries in memory
           (fetch_artifact), checks the package statically (the same function, static tier: size
           and unpack limits, top-level directory, pion-package.json naming GITHUB_SHA and the
           platform its file name says; nothing in a package is ever executed here) and uploads it to the
           prerelease `ci-toolchains-<first hex digit of the sha>` of this repository, where
           `.github/actions/setup-pion` (`mode: fetch`) finds it by `PION_REV` and platform alone:

               https://github.com/<owner>/<repo>/releases/download/ci-toolchains-<sha[0]>/<asset>

Best effort, not every commit: a `main` push that only touches `paths-ignore` files does not run
CI, a `main` run superseded in the shared concurrency group never runs, and a bootstrap job that
reaches `stage` too late (start_by), finishes it too late to hand it off (handoff_by) or fails it
publishes nothing for its platform (the others are
published). Re-running the run's failed jobs runs both steps again (first write wins).
`setup-pion-ci.py status` shows what is published.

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
  * only a package setup-pion's fetch would accept goes up: `stage` checks what it built with the
    executing tier of setup-pion-ci.py toolchain_package_check; `publish` checks it again with the
    static tier before uploading, and reports a publish done only after a fresh listing shows
    both assets uploaded and the published pair, read back anonymously with the fetch's bounded
    download (http_get), passes the fetch's pair rule, its sha256 and that static tier;
  * the process holding the write token executes nothing it did not write itself: `publish`
    starts no child process at all; it reads and unpacks packages only through
    unpack_toolchain's limits (entry count, bytes written, path checks before anything is
    written) into its own temporary directories;
  * only a push to refs/heads/main publishes; its merge_group may also stage
    (PION_TOOLCHAIN_PUBLISH=off only turns it off); elsewhere only --dry-run, which
    stages without an artifact or checks a --dist without uploading;
  * provenance: `stage` packages the checked-out HEAD (read from .git, no git process; GITHUB_SHA,
    when set, must be it) and assumes the working tree is that commit's clean checkout, which
    actions/checkout provides on both events. `publish` accepts only packages named
    and labelled (pion-package.json) for GITHUB_SHA, which must also be its own checked-out HEAD,
    from this run or a verified queue run for that same commit;
  * the token is read once at start-up and removed from the environment before anything else
    runs; it is used only for HTTPS API / upload requests (plain HTTP only to a loopback test
    server), which never follow redirects; public assets are read anonymously; `stage` needs and
    uses none;
  * fail-open for the job: both CI steps have `continue-on-error`, `stage` does not start past
    start_by() seconds into its job and hands off only by handoff_by(), and a watchdog ends either
    at its deadline (children included). Not silent: `stage` outputs its `reason`, and `publish`
    writes a per-platform table to the job summary with a warning per missing platform.

Usage (Python 3 stdlib only):
  discover-reuse [--repo OWNER/REPO] [--api URL]
  stage    --pionc P [--out-dir out] [--dist D] [--dry-run] [--rev SHA]
  publish  [--keep N] | --dry-run --dist D
"""

import argparse
import concurrent.futures
import datetime
import hashlib
import http.client
import importlib.util
import json
import math
import os
import platform as pyplatform
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MACOS_MINOS = "12.0"  # Match the bootstrap job, independently cap what it hands us.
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
# Time budget of the CI steps, in seconds after JOB_START_EPOCH (each job has `timeout-minutes: 3`,
# 180 s). In a bootstrap job the package is handed off by actions/upload-artifact after `stage`,
# outside any watchdog (a step's `timeout-minutes` is whole minutes: the runner truncates 0.5 to
# 0, no limit), so `stage` hands off only when the rest of the job fits by measured bounds:
#   elapsed + UPLOAD_ALLOWANCE + POST_ALLOWANCE[platform] + HANDOFF_MARGIN <= JOB_CAP.
# UPLOAD_ALLOWANCE = 10: the slowest artifact upload in those jobs (`Upload ...` steps of the 40
#   main runs up to 267d18c8, 2026-12-10: 2-10 s, archives of several MB to 20 MB); the 18
#   hand-offs of the toolchain package itself (4-5 MB) in the first four main runs after the
#   split (a9838eff..f516a6f9) took 1-2 s. It was 20 (twice the slowest) until two Windows ARM64
#   runs in a row reached their stage 3 s past a start gate of 116 s and published nothing: a
#   rarer, visible failure (an upload stalled past the allowance runs into the job's 180 s cap)
#   instead of a frequent, silent one.
# POST_ALLOWANCE: per platform, the longest time from where `stage` sits to the end of the job
#   (its remaining steps and post steps) in those runs, plus 2 s.
# STAGE_SECONDS: per platform, the stage measured on the first publishing run (267d18c8):
#   `--release` build + package-release.sh with its self-check, rounded up.
# Per platform, then: the stage's watchdog ends it at handoff_by() (past it the package could not
# be handed off anyway), and it does not start after start_by() = handoff_by() - STAGE_SECONDS.
# Where the Windows ARM64 stage starts (the latest of the five): the 20 most recent runs of that
# job up to f516a6f9 (pull requests included) median 115 s, p90 124 s, max 126 s; start gate 126 s.
# The residual risk: an upload that GitHub's side stalls past the allowance still runs into the
# job's 180 s cap, as can every artifact upload these jobs already make.
JOB_CAP = 180
UPLOAD_ALLOWANCE = 10
HANDOFF_MARGIN = 5
POST_ALLOWANCE = {"darwin-arm64": 8, "linux-x86_64": 5, "linux-arm64": 8, "windows-x86_64": 9, "windows-arm64": 13}
STAGE_SECONDS = {"darwin-arm64": 5, "linux-x86_64": 6, "linux-arm64": 3, "windows-x86_64": 11, "windows-arm64": 26}


def handoff_by(plat):
    """The latest second into a bootstrap job at which `stage` may still hand its package off."""
    return JOB_CAP - UPLOAD_ALLOWANCE - POST_ALLOWANCE.get(plat, max(POST_ALLOWANCE.values())) - HANDOFF_MARGIN


def start_by(plat):
    return handoff_by(plat) - STAGE_SECONDS.get(plat, max(STAGE_SECONDS.values()))


#   PUBLISH_DEADLINE = 160: the watchdog of `publish`, in toolchain-publish's own 180 s.
PUBLISH_DEADLINE = 160
DEADLINE = PUBLISH_DEADLINE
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
    """The commit `stage` builds and names a package after: always the checked-out HEAD.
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
        # fixed-point compiler builds the `--release` pionc, through the one official entry
        # (scripts/build-pionc-release.sh), so the package's pionc has the same objects and link
        # id as the release build and the installed compiler.
        e = child_env({
            "PION_QBE": os.path.join(out_dir, "qbe" + exe),
            "PION_RT_LIB": os.path.join(out_dir, "libpionrt_cli.a"),
            "TMPDIR": sh_path(work),  # its fresh cache lives under the work directory the watchdog cleans
        })
        if plat == "darwin-arm64":
            e["MACOSX_DEPLOYMENT_TARGET"] = MACOS_MINOS
        unstripped = ""
        if plat == "linux-x86_64":
            unstripped = os.path.join(work, "pionc_release_unstripped")
            e["PION_UNSTRIPPED_OUT"] = sh_path(unstripped)
        run_step("pionc --release build", ["sh", sh_path(os.path.join(ROOT, "scripts", "build-pionc-release.sh")), sh_path(pionc), sh_path(release)],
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
        # Reuse the prebuilt std C objects when this job's bootstrap already produced them.
        std_c_target = _SP.TOOLCHAIN_TARGETS.get(plat, "")
        std_c_dir = os.path.join(out_dir, "std-c-obj", std_c_target) if std_c_target else ""
        if std_c_dir and os.path.isfile(os.path.join(std_c_dir, "manifest.tsv")):
            pe["PION_STD_C_OBJS"] = sh_path(std_c_dir)
        for k in ("PION_TARGET", "PION_SRC", "PION_REGISTRY"):
            pe.pop(k, None)
        if plat == "windows-x86_64":
            pe["PION_REQUIRE_DLL_CHECK"] = "1"  # MinGW objdump is in the UCRT64 gcc package
        if plat == "darwin-arm64":
            pe["MACOSX_DEPLOYMENT_TARGET"] = MACOS_MINOS
            pe["PION_MACOS_MINOS_MAX"] = MACOS_MINOS
        if unstripped:
            pe["PION_UNSTRIPPED_PIONC"] = sh_path(unstripped)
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
        return f"cannot check it: {e.__class__.__name__}: {_SP.redact_text(str(e))}"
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


def read_timeout_s():
    """Seconds one connect or read of a public download may wait: 10, or less with
    PION_TOOLCHAIN_READ_TIMEOUT_S (1-10; it can only shorten the wait, e.g. in tests)."""
    v = os.environ.get("PION_TOOLCHAIN_READ_TIMEOUT_S", "").strip()
    try:
        f = float(v) if v else 10.0
    except ValueError:
        return 10.0
    return min(10.0, max(1.0, f)) if math.isfinite(f) else 10.0


def public_get(url, timeout, max_bytes, sink=None):
    """Anonymous GET of a public asset with the fetch's own bounded download (setup-pion-ci.py
    http_get: HTTPS, plain HTTP only to loopback, on the first URL and every redirect; at most
    `max_bytes`, streamed to `sink` when given; a short read is an error). Returns (bytes or
    None, sha256 hex)."""
    try:
        return _SP.http_get(url, time.monotonic() + timeout, max_bytes, sink=sink, read_timeout=read_timeout_s())
    except _SP.ToolchainMiss as e:
        raise Fail(f"GET {_SP.redact_url(url)}: {_SP.redact_text(e.reason)}")


class _Discard:
    def write(self, b):
        pass


class GitHub:
    def __init__(self, api, repo, token):
        self.api = api.rstrip("/")
        self.repo = repo
        self.token = token
        self.calls = 0
        self._lock = threading.Lock()
        host = urllib.parse.urlparse(self.api).netloc
        # The only hosts the token goes to: the API, and its uploads host.
        self.hosts = {host} | ({"uploads." + host[4:]} if host.startswith("api.") else set())

    def request(self, method, url, body=None, ctype="application/json", ok=(200, 201, 204)):
        if not url.startswith("http"):
            url = f"{self.api}/repos/{self.repo}{url}"
        u = urllib.parse.urlparse(url)
        if u.netloc not in self.hosts or not (u.scheme == "https" or (u.scheme == "http" and u.hostname in LOOPBACK)):
            raise Fail(f"refusing to send the token to {_SP.redact_url(url)} (HTTPS to {sorted(self.hosts)} only; plain HTTP only to loopback)")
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
        with self._lock:
            self.calls += 1
        try:
            with AUTH_OPENER.open(req, timeout=60 if isinstance(body, bytes) else 15) as r:
                payload, status = r.read(), r.status
        except urllib.error.HTTPError as e:
            status, payload = e.code, e.read()
        except (urllib.error.URLError, OSError, http.client.HTTPException) as e:
            raise Fail(f"{method} {_SP.redact_url(url)}: {_SP.net_error_kind(e)}")
        if status not in ok:
            raise HttpStatus(status, f"{method} {_SP.redact_url(url)}: HTTP {status}: {_SP.redact_text(repr(payload[:300]))}")
        return json.loads(payload) if payload.strip() else None

    def redirect_location(self, url):
        """The Location an authenticated GET of `url` redirects to, without following it: the
        token stays with the API; the next hop is read anonymously (public_get)."""
        if not url.startswith("http"):
            url = f"{self.api}/repos/{self.repo}{url}"
        u = urllib.parse.urlparse(url)
        if u.netloc not in self.hosts or not (u.scheme == "https" or (u.scheme == "http" and u.hostname in LOOPBACK)):
            raise Fail(f"refusing to send the token to {_SP.redact_url(url)}")
        req = urllib.request.Request(url, method="GET", headers={
            "Accept": "application/vnd.github+json", "Authorization": f"Bearer {self.token}",
            "User-Agent": "pion-ci-toolchain", "X-GitHub-Api-Version": "2022-11-28"})
        with self._lock:
            self.calls += 1
        try:
            with AUTH_OPENER.open(req, timeout=15) as r:
                raise Fail(f"GET {_SP.redact_url(url)}: HTTP {r.status} without the expected redirect")
        except urllib.error.HTTPError as e:
            if e.code in (301, 302, 303, 307, 308) and e.headers.get("Location"):
                return urllib.parse.urljoin(url, e.headers["Location"])
            raise HttpStatus(e.code, f"GET {_SP.redact_url(url)}: HTTP {e.code}")
        except (urllib.error.URLError, OSError, http.client.HTTPException) as e:
            raise Fail(f"GET {_SP.redact_url(url)}: {_SP.net_error_kind(e)}")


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


def _asset_state(assets, rev, plat):
    archive, sha_name = asset_names(rev, plat)
    for name in (archive, sha_name):
        x = assets.get(name)
        if x is not None and x.get("state") != "uploaded" and age(x) < STALE_UPLOAD_S:
            return f"busy:{name} is being uploaded by another run ({age(x):.0f}s ago)"
    arc = assets.get(archive)
    if arc is not None and arc.get("state") == "uploaded":
        return "verify"
    return "build"


def evaluate(gh, rev, plat):
    """(release, assets, state): `verify` (archive published: nothing to build), `build` or
    `busy:<why>`."""
    rel = get_release(gh, rev)
    assets = list_assets(gh, rel)
    return rel, assets, _asset_state(assets, rev, plat)


def upload(gh, rel, path, name, ctype, say=log):
    base = rel["upload_url"].split("{", 1)[0]
    with open(path, "rb") as f:
        data = f.read()
    asset = gh.request("POST", f"{base}?name={urllib.parse.quote(name)}", data, ctype=ctype)
    say(f"uploaded {name} ({len(data)} bytes)")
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


def _upload_platform(gh, rel, assets, rev, plat, dist, say=log):
    """Upload the missing archive and checksum for one platform (first write wins) into `assets`."""
    archive, sha_name = asset_names(rev, plat)

    def usable(name):
        x = assets.get(name)
        if x is None or x.get("state") == "uploaded":
            return x
        if age(x) < STALE_UPLOAD_S:
            raise Fail(f"{name} is being uploaded by another run ({age(x):.0f}s ago)")
        # An upload that never finished (older than STALE_UPLOAD_S) is never served: redo it.
        gh.request("DELETE", f"/releases/assets/{x['id']}", ok=(204, 404))
        say(f"deleted the stale incomplete upload of {name} (state {x.get('state')}, {age(x):.0f}s old)")
        assets.pop(name)
        return None

    arc = usable(archive)
    local_sha = None  # set only when the published archive is this run's own upload
    if arc is None:
        if dist is None:
            raise Fail(f"{archive} is not published and there is nothing to upload")
        try:
            arc = upload(gh, rel, os.path.join(dist, archive), archive,
                         "application/zip" if archive.endswith(".zip") else "application/gzip", say=say)
            assets[archive] = arc
            local_sha = sha256_file(os.path.join(dist, archive))
        except HttpStatus as e:
            if e.status != 422:  # 422: a concurrent run of the same commit uploaded it first
                raise
            assets.update(list_assets(gh, rel))
            arc = assets.get(archive)
            if arc is None or arc.get("state") != "uploaded":
                raise
            say(f"{archive} was published concurrently (first write wins); not replacing it")
    else:
        say(f"{archive} is already published (first write wins); not replacing it")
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
            assets[sha_name] = upload(gh, rel, tmp, sha_name, "text/plain", say=say)
        except HttpStatus as e:
            if e.status != 422:  # 422: another run uploaded it first (verify_published checks it)
                raise
            say(f"{sha_name} was published concurrently (first write wins); checking it")
        finally:
            _SP.remove_tree(tmp_dir, "publisher work directory")
    else:
        say(f"{sha_name} is already published (first write wins); checking it")
    return archive, sha_name, want


def publish(gh, rel, assets, rev, plat, dist, keep):
    """Upload what is missing (first write wins) and prune; `dist` may be None when the archive is
    already published."""
    t0 = time.time()
    rel = rel or ensure_release(gh, rev)
    archive, sha_name, want = _upload_platform(gh, rel, assets, rev, plat, dist)
    verify_published(gh, rel, assets, archive, sha_name, want)
    # The listing verify_published took: every API call counts against the repository's
    # GITHUB_TOKEN budget of 1000 requests per hour.
    pruned = prune(gh, assets, plat, keep, rev)
    log(f"publish done in {time.time() - t0:.1f}s ({gh.calls} API calls, pruned {pruned} assets): "
        f"https://github.com/{gh.repo}/releases/download/{release_tag(rev)}/{archive}")


def _verify_assets(assets, archive, sha_name, digest, say=log):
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
    say(f"verified {archive} + {sha_name} as setup-pion's fetch checks them (pair, bytes, identity)")


def verify_published(gh, rel, assets, archive, sha_name, digest):
    """Before reporting success: a fresh listing has both assets `uploaded`, and the published
    pair passes the fetch's own rule (setup-pion-ci.py toolchain_pair_problem: the `.sha256` is one
    line naming `archive` with the archive's digest `digest`). Anything else is a failure: a
    downstream fetch would refuse this pair."""
    assets.clear()
    assets.update(list_assets(gh, rel))
    _verify_assets(assets, archive, sha_name, digest)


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
    if not token.strip() or not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
        raise Fail("GH_TOKEN/GITHUB_TOKEN and --repo/GITHUB_REPOSITORY are required for GitHub API calls")
    return GitHub(a.api or os.environ.get("GITHUB_API_URL") or "https://api.github.com", repo, token)


# ---------------------------------------------------------------------------
# the CI entry points: stage (bootstrap jobs, read-only) and publish (toolchain-publish)
# ---------------------------------------------------------------------------

QUEUE_BRANCH = "gh-readonly-queue/main/"
ID_RE = re.compile(r"[1-9][0-9]{0,18}")


def gate(a, env=None):
    """Only main publishes. Its queue may stage artifacts for that later push."""
    env = os.environ if env is None else env
    if env.get("PION_TOOLCHAIN_PUBLISH", "").strip().lower() == "off":
        return "PION_TOOLCHAIN_PUBLISH=off"
    ev, ref = env.get("GITHUB_EVENT_NAME", ""), env.get("GITHUB_REF", "")
    if ev == "push" and ref == "refs/heads/main":
        return ""
    if a.cmd == "stage" and ev == "merge_group" and ref.startswith("refs/heads/" + QUEUE_BRANCH):
        return ""
    return f"event {ev or '<none>'} on {ref or '<none>'}"


def api_id(value):
    return type(value) is int and 0 < value < 10**19


def current_workflow(gh, run_id):
    run = gh.request("GET", f"/actions/runs/{run_id}")
    if not isinstance(run, dict) or not api_id(run.get("workflow_id")):
        raise Fail("missing or invalid workflow_id for the current run")
    return run["workflow_id"]


def queue_run(run, workflow_id, rev):
    # REST head_branch is e.g. gh-readonly-queue/main/pr-715-<base>, without refs/heads/.
    # It can be null. Never accept a different branch when GitHub supplies one.
    if not isinstance(run, dict):
        return False
    branch = run.get("head_branch")
    return (api_id(run.get("id")) and run.get("event") == "merge_group"
            and run.get("status") == "completed" and run.get("conclusion") == "success"
            and run.get("head_sha") == rev and api_id(run.get("workflow_id"))
            and run["workflow_id"] == workflow_id
            and (branch in (None, "") or isinstance(branch, str) and branch.startswith(QUEUE_BRANCH)))


MAX_ARTIFACT_PAGES = 20
ARTIFACT_DIGEST = re.compile(r"sha256:[0-9a-f]{64}")


def usable_artifact(art):
    # Allow time for the push publisher to start and download all five packages.
    digest = art.get("digest")
    if art.get("expired") is not False or not isinstance(digest, str) or not ARTIFACT_DIGEST.fullmatch(digest):
        return False
    expires = art.get("expires_at")
    if expires in (None, ""):
        return True
    try:
        return parse_time(expires) - time.time() >= 300
    except (TypeError, ValueError, OverflowError, OSError):
        return False


def queue_artifacts(gh, source, rev):
    ids = {}
    names = {"toolchain-" + p: p for p in PLATFORMS}
    path = f"/actions/runs/{source}/artifacts?per_page=100"
    for page in range(1, MAX_ARTIFACT_PAGES + 1):
        data = gh.request("GET", path if page == 1 else f"{path}&page={page}")
        items = data["artifacts"]
        total = data["total_count"]
        if type(total) is not int or not 0 <= total <= 100 * MAX_ARTIFACT_PAGES:
            raise Fail(f"invalid artifact count or more than {MAX_ARTIFACT_PAGES} pages")
        for art in items:
            plat = names.get(art.get("name"))
            run = art.get("workflow_run")
            if (plat and usable_artifact(art) and api_id(art.get("id"))
                    and isinstance(run, dict) and api_id(run.get("id"))
                    and run["id"] == source and run.get("head_sha") == rev):
                ids[plat] = max(ids.get(plat, 0), art["id"])
        if page * 100 >= total:
            break
        if not items:
            raise Fail("empty page in queue artifact listing")
    return ids


MAIN_CACHE_GROUPS = frozenset({
    "x64-e2e", "arm64-prep", "wasmi", "msys2-ucrt64", "msys2-clangarm64",
    "qbe-darwin-arm64", "qbe-windows-x86_64", "qbe-windows-arm64", "qbe-san-linux-x86_64", "qbe-san-linux-arm64",
})


def check_main_caches(gh, prefixes):
    # hashFiles returns "" on no match. Never accept a broader prefix, or
    # copies of one warm cache in place of distinct producers.
    # Structural prefix errors fail closed (full fallback); a valid prefix that
    # is simply cold on refs/heads/main is returned so only its producer group
    # (and jobs that consume its output) re-run while unrelated jobs still reuse.
    expected = set(MAIN_CACHE_GROUPS)
    missing = []
    for prefix in prefixes:
        zig = re.fullmatch(r"cross-zig-[0-9.]+-linux-(x64-e2e|arm64-prep)-v[0-9]+-[0-9a-f]{64}-", prefix)
        msys2 = re.fullmatch(r"(msys2-(?:ucrt64|clangarm64))-v[0-9]+-[a-z0-9-]+", prefix)
        qbe = re.fullmatch(r"(qbe-(?:darwin-arm64|windows-(?:x86_64|arm64)|san-linux-(?:x86_64|arm64)))-v[0-9]+-[0-9a-f]{64}-", prefix)
        if not zig and not msys2 and not qbe and not re.fullmatch(r"wasm-plugin-wasmi-linux-x64-[0-9a-f]{64}", prefix):
            raise Fail("invalid cache prefix or missing input hash")
        group = zig[1] if zig else msys2[1] if msys2 else qbe[1] if qbe else "wasmi"
        if group not in expected:
            raise Fail(f"duplicate cache group {group}")
        expected.remove(group)
        # Match the first restore key. A newer partial fill must not hide a full cache.
        key = prefix + "full-" if zig else prefix
        query = urllib.parse.urlencode({"ref": "refs/heads/main", "key": key, "per_page": 100})
        data = gh.request("GET", "/actions/caches?" + query)
        keys = [c["key"] for c in data["actions_caches"] if c.get("ref") == "refs/heads/main"]
        hit = any(k.startswith(key) for k in keys) if (zig or qbe) else key in keys
        if data["total_count"] < 1 or not hit:
            missing.append(group)
    if expected:
        raise Fail(f"missing cache prefixes: {', '.join(sorted(expected))}")
    return sorted(missing)


def discover_reuse(a):
    env = os.environ
    if (env.get("GITHUB_EVENT_NAME") != "push" or env.get("GITHUB_REF") != "refs/heads/main"
            or env.get("PION_MERGE_QUEUE") != "on"):
        raise Fail("not a main push in queue mode")
    rev, run_id = env.get("GITHUB_SHA", "").lower(), env.get("GITHUB_RUN_ID", "")
    if not SHA_RE.fullmatch(rev) or not ID_RE.fullmatch(run_id):
        raise Fail("invalid GITHUB_SHA or GITHUB_RUN_ID")
    prefixes = [s.strip() for s in re.split(r"[,\n]", env.get("PION_CACHE_PREFIXES", "")) if s.strip()]
    gh = github_from_env(a)
    workflow_id = current_workflow(gh, run_id)
    data = gh.request("GET", f"/actions/workflows/{workflow_id}/runs?head_sha={rev}&event=merge_group&status=success&per_page=10")
    source = max((r["id"] for r in data["workflow_runs"] if queue_run(r, workflow_id, rev)), default=None)
    if not source or str(source) == run_id:
        raise Fail(f"no successful merge_group run for {rev}")
    miss_caches = check_main_caches(gh, prefixes)
    ids = {} if env.get("PION_TOOLCHAIN_PUBLISH", "").strip().lower() == "off" else queue_artifacts(gh, source, rev)
    return source, ids, miss_caches


def cmd_discover_reuse(a):
    """Reuse the completed merge_group run's E2E/parity, warm cache producers and any valid
    staged toolchains; missing caches or staged platforms re-run only their own group.
    Discovery failure restores the full main path."""
    try:
        source, ids, miss_caches = discover_reuse(a)
        cache_msg = "all main caches present" if not miss_caches else f"missing main caches: {', '.join(miss_caches)}"
        off = os.environ.get("PION_TOOLCHAIN_PUBLISH", "").strip().lower() == "off"
        if off:
            log(f"reusing merge_group run {source} ({cache_msg}, publishing off)")
        else:
            reused = [p for p in PLATFORMS if p in ids]
            missing = [p for p in PLATFORMS if p not in ids]
            log(f"reusing merge_group run {source} ({cache_msg}; "
                f"reused: {', '.join(reused) or 'none'}; missing: {', '.join(missing) or 'none'})")
    except Exception as e:
        log("running main jobs: " + one_line(e if isinstance(e, Fail) else type(e).__name__))
        source, ids, miss_caches = "", {}, []
    outputs = {"reuse_art_" + p.replace("-", "_"): ids.get(p, "") for p in PLATFORMS}
    outputs["reuse_run_id"] = source
    outputs["reuse_miss_caches"] = ",".join(miss_caches)
    write_outputs(outputs)
    return 0


def publish_source(gh, run_id, rev):
    """The write job independently verifies any cross-run hand-off before fetching anything."""
    source = os.environ.get("PION_TOOLCHAIN_SOURCE_RUN_ID", "")
    if not source or source == run_id:
        return run_id
    if not ID_RE.fullmatch(source):
        raise Fail("invalid PION_TOOLCHAIN_SOURCE_RUN_ID")
    workflow_id = current_workflow(gh, run_id)
    run = gh.request("GET", f"/actions/runs/{source}")
    if not queue_run(run, workflow_id, rev) or str(run["id"]) != source:
        raise Fail(f"run {source} is not a successful main merge_group run of workflow {workflow_id} for {rev}")
    return source


def job_start():
    start = os.environ.get("JOB_START_EPOCH", "").strip()
    return int(start) if re.fullmatch(r"\d+", start) else None


def one_line(text, limit=200):
    """`text` as one short line (a step output, a summary cell): control characters and `|` as
    spaces, at most `limit` characters."""
    t = re.sub(r"[\x00-\x20\x7f|]+", " ", _SP.redact_text(str(text))).strip()
    return t if len(t) <= limit else t[: limit - 1] + "…"


def write_output(name, value):
    write_outputs({name: value})


def write_outputs(outputs):
    path = os.environ.get("GITHUB_OUTPUT", "")
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write("".join(f"{name}={value}\n" for name, value in outputs.items()))


def cmd_stage(a):
    start = job_start()
    plat = host_platform()
    first = a.start_by if a.start_by is not None else start_by(plat)
    if start is not None and time.time() - start > first:
        late = time.time() - start
        warn("toolchain not staged",
             f"the job is {late:.0f}s in (> {first}s for {plat}): not starting the per-commit toolchain build")
        write_output("reason", f"not started: {late:.0f}s into the job, start gate {first}s")
        return 1
    why_not = gate(a)
    if why_not and not a.dry_run:
        log(f"not staging: {why_not}")
        return 0
    rev = build_rev(a)
    deadline = a.deadline_s if a.deadline_s is not None else handoff_by(plat)
    start_watchdog((start + deadline) if start is not None else time.time() + 55, f"toolchain {rev[:12]} {plat} (stage)")
    try:
        build_package(a)
    except Exception as e:
        if not a.dry_run:
            write_output("reason", "stage failed: " + one_line(str(e) if isinstance(e, Fail) else e.__class__.__name__))
        raise
    if a.dry_run:
        log("dry run: packaged and checked, nothing staged for publishing")
        return 0
    elapsed = time.time() - start if start is not None else 0.0
    if handoff_ok(elapsed, plat):
        write_output("handoff", "true")
        write_output("reason", f"handed off: staged {elapsed:.0f}s into the job")
        log(f"staged in {os.path.abspath(a.dist)} for toolchain-publish, {elapsed:.0f}s into the job (hand-off by {handoff_by(plat)}s)")
    else:
        write_output("handoff", "false")
        write_output("reason", f"not handed off: staged {elapsed:.0f}s into the job, hand-off limit {handoff_by(plat)}s")
        notice("toolchain not handed off",
               f"{plat}: staged {elapsed:.0f}s into the job; handing it off needs up to {UPLOAD_ALLOWANCE} + "
               f"{POST_ALLOWANCE.get(plat)} + {HANDOFF_MARGIN} s more, past the {JOB_CAP} s cap: no package for {plat} this run")
    return 0


def handoff_ok(elapsed, plat):
    """Whether the artifact upload and the rest of the job fit in the job's cap by measured bounds."""
    return elapsed <= handoff_by(plat)


def publish_candidates(dist, rev):
    """{platform: archive name} of the packages in `dist` named for `rev` (a .sha256 beside each),
    and what else is there (never published)."""
    found, other = {}, []
    names = sorted(os.listdir(dist)) if os.path.isdir(dist) else []
    for n in names:
        m = ASSET_RE.fullmatch(n)
        if m and m.group(1) == rev and m.group(2) in PLATFORMS and not m.group(3) and asset_names(rev, m.group(2))[0] == n \
                and os.path.isfile(os.path.join(dist, n)) and os.path.isfile(os.path.join(dist, n + ".sha256")):
            found[m.group(2)] = n
    for n in names:
        if n not in found.values() and not (n.endswith(".sha256") and n[:-7] in found.values()):
            other.append(n)
    return found, other


def check_staged(dist, rev, plat, archive):
    """The static checks `publish` makes on a staged package before any upload: its `.sha256` is
    the fetch's pair for this archive, and the archive passes the static tier of the fetch's
    acceptance function for `rev` / `plat` (nothing in it is executed)."""
    path = os.path.join(dist, archive)
    with open(os.path.join(dist, archive + ".sha256"), "rb") as f:
        body = f.read(_SP.TOOLCHAIN_SHA_MAX + 1)
    kind, why = _SP.toolchain_pair_problem(archive, body, sha256_file(path))
    if kind:
        raise Fail(f"staged {archive}: {why}")
    why = identity_problem(path, rev, plat, execute=False)
    if why:
        raise Fail(f"staged {archive} would be refused by setup-pion's fetch: {why}")


ARTIFACT_ENV = "PION_TOOLCHAIN_ARTIFACT_"  # + platform, upper case, `-` as `_`: its artifact ID
# A staged artifact is a ZIP of one ~4-5 MB archive and its .sha256: 64 MiB is an order of
# magnitude of headroom, and the most a single entry may expand to when read.
ARTIFACT_MAX = 64 << 20
ARTIFACT_CD_MAX = 4096  # central directory bytes: two entries need a few hundred


def artifact_env(plat):
    return ARTIFACT_ENV + plat.upper().replace("-", "_")


def fetch_artifact(gh, plat, art_id, rev, allowed_runs, into):
    """This platform's staged package, from the artifact `art_id` its bootstrap job reported, into
    the new directory `into`: the artifact must belong to an allowed run (this run, or the
    independently verified merge_group run) and commit, carry exactly the
    name `toolchain-<plat>`, not be expired, and its ZIP (fetched from the store anonymously,
    bounded) must hash to the server's `digest`. The ZIP is read in memory: it must hold exactly
    the two expected entries (compared as strings: no path it names is ever used), regular files,
    not encrypted, each read to its size limit + 1; the bytes go to files this process creates
    itself (O_EXCL) under the names it computed. Raises Fail; nothing is written elsewhere."""
    allowed = {allowed_runs} if isinstance(allowed_runs, str) else set(allowed_runs)
    if not re.fullmatch(r"[1-9]\d{0,18}", art_id):
        raise Fail(f"artifact ID {art_id[:40]!r} is not a number")
    meta = gh.request("GET", f"/actions/artifacts/{art_id}")
    if not isinstance(meta, dict):
        raise Fail(f"artifact {art_id}: its metadata is not an object")
    wr = meta.get("workflow_run")
    for field, value, types in (("workflow_run", wr, (dict,)), ("name", meta.get("name"), (str,)), ("expired", meta.get("expired"), (bool,)),
                                ("digest", meta.get("digest"), (str,))):
        if not isinstance(value, types):
            raise Fail(f"artifact {art_id}: metadata field {field} is {type(value).__name__}, not {types[0].__name__}")
    if not isinstance(wr.get("id"), int) or isinstance(wr.get("id"), bool) or not isinstance(wr.get("head_sha"), str):
        raise Fail(f"artifact {art_id}: workflow_run.id / head_sha have the wrong types")
    if str(wr.get("id")) not in allowed:
        if len(allowed) == 1:
            raise Fail(f"artifact {art_id} belongs to run {wr.get('id')}, not this run {next(iter(allowed))}")
        raise Fail(f"artifact {art_id} belongs to run {wr.get('id')}, not allowed runs {', '.join(sorted(allowed))}")
    if wr.get("head_sha") != rev:
        raise Fail(f"artifact {art_id} was made for {wr.get('head_sha')}, not {rev}")
    if meta.get("name") != "toolchain-" + plat:
        raise Fail(f"artifact {art_id} is named {meta.get('name')!r}, not toolchain-{plat}")
    if meta.get("expired") is not False:
        raise Fail(f"artifact {art_id} is expired")
    digest = str(meta.get("digest") or "")
    if not ARTIFACT_DIGEST.fullmatch(digest):
        raise Fail(f"artifact {art_id} has no sha256 digest in its metadata")
    zpath = os.path.join(into, "artifact.zip")
    with open(zpath, "xb") as f:
        _, got = public_get(gh.redirect_location(f"/actions/artifacts/{art_id}/zip"), 60, ARTIFACT_MAX, sink=f)
    if got != digest[7:]:
        raise Fail(f"artifact {art_id}: downloaded bytes hash to {got}, the server says {digest[7:]}")
    pkg = os.path.join(into, "pkg")
    os.mkdir(pkg)
    return pkg, read_artifact_zip(zpath, art_id, rev, plat, pkg)


def check_zip_trailer(zpath, art_id):
    """Before zipfile indexes anything, only the form actions/upload-artifact produces: the
    end-of-central-directory record is the file's last 22 bytes (no comment), on one disk, with at
    most two entries in a central directory of at most ARTIFACT_CD_MAX bytes inside the file, and
    the 20 bytes in front of it (where zipfile looks, by absolute offset) are no ZIP64 locator."""
    size = os.path.getsize(zpath)
    if size < 22:
        raise Fail(f"artifact {art_id}: no ZIP end record")
    with open(zpath, "rb") as f:
        f.seek(size - 22)
        end = f.read(22)
        f.seek(max(0, size - 42))
        before = f.read(min(20, size - 22))
    if end[:4] != b"PK\x05\x06":
        raise Fail(f"artifact {art_id}: no ZIP end record in the last 22 bytes (a comment or trailing data)")
    disk, cd_disk, n_disk, n_total, cd_size, cd_off, comment = struct.unpack("<HHHHIIH", end[4:22])
    if comment:
        raise Fail(f"artifact {art_id}: the ZIP end record carries a {comment}-byte comment")
    if disk or cd_disk or n_disk != n_total:
        raise Fail(f"artifact {art_id}: a multi-disk ZIP")
    if before[:4] == b"PK\x06\x07":
        raise Fail(f"artifact {art_id}: a ZIP64 archive")
    if n_total > 2 or cd_size > ARTIFACT_CD_MAX or cd_off + cd_size > size - 22:
        raise Fail(f"artifact {art_id}: its ZIP declares {n_total} entries in a {cd_size}-byte directory")


def read_artifact_zip(zpath, art_id, rev, plat, pkg):
    """The two expected entries of the artifact's ZIP into the new directory `pkg` (see
    fetch_artifact); returns the archive's name."""
    archive, sha_name = asset_names(rev, plat)
    limits = {archive: ARTIFACT_MAX, sha_name: _SP.TOOLCHAIN_SHA_MAX}
    check_zip_trailer(zpath, art_id)
    try:
        with zipfile.ZipFile(zpath) as zf:
            infos = zf.infolist()
            names = [i.filename for i in infos]
            if len(names) != 2 or set(names) != set(limits):
                raise Fail(f"artifact {art_id} holds {names[:4]!r}{'...' if len(names) > 4 else ''}, not exactly {archive} and {sha_name}")
            for info in infos:
                mode = (info.external_attr >> 16) & 0o170000
                if info.flag_bits & 0x1:
                    raise Fail(f"artifact {art_id}: {info.filename} is encrypted")
                if mode and mode != stat.S_IFREG:
                    raise Fail(f"artifact {art_id}: {info.filename} is not a regular file")
                cap = limits[info.filename]
                if info.file_size > cap:
                    raise Fail(f"artifact {art_id}: {info.filename} declares {info.file_size} bytes (> {cap})")
                with zf.open(info) as src:
                    data = src.read(cap + 1)
                if len(data) > cap:
                    raise Fail(f"artifact {art_id}: {info.filename} is over {cap} bytes")
                name = archive if info.filename == archive else sha_name  # our own string, not the entry's
                fd = os.open(os.path.join(pkg, name), os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_BINARY", 0), 0o600)
                with os.fdopen(fd, "wb") as out:
                    out.write(data)
    except (zipfile.BadZipFile, zipfile.LargeZipFile, RuntimeError, NotImplementedError, EOFError, OSError, ValueError) as e:
        raise Fail(f"artifact {art_id}: unreadable ZIP: {e.__class__.__name__}: {e}")
    return archive


def cmd_publish(a):
    why_not = gate(a)
    if why_not and not a.dry_run:
        log(f"not publishing: {why_not}")
        return 0
    if a.dist and not a.dry_run:
        raise Fail("--dist is for --dry-run only: publishing takes artifacts by ID")
    start = job_start()
    start_watchdog((start + a.deadline_s) if start is not None else time.time() + 120, "toolchain publish")
    rev = os.environ.get("GITHUB_SHA", "").strip().lower()
    head = head_rev()
    if not rev:
        if not a.dry_run:
            raise Fail("GITHUB_SHA is required to publish")
        rev = head
    if not SHA_RE.fullmatch(rev) or rev != head:
        raise Fail(f"GITHUB_SHA {rev!r} is not the checked-out commit {head}: not publishing")
    failed, ok = [], {}
    # What became of each platform this run, for the job summary (`published`, or why not).
    result = {}
    work = tempfile.mkdtemp(prefix="pion-ci-publish-")
    try:
        if a.dry_run:
            dist = os.path.abspath(a.dist or os.path.join(ROOT, "out", "ci-toolchain"))
            found, other = publish_candidates(dist, rev)
            for n in other:
                warn("toolchain publish", f"{n} in {dist} is not a staged package of {rev}: ignored")
            staged = {plat: (dist, name) for plat, name in found.items()}
            gh = None
        else:
            run_id = os.environ.get("GITHUB_RUN_ID", "").strip()
            if not ID_RE.fullmatch(run_id):
                raise Fail("GITHUB_RUN_ID is required to publish")
            gh = github_from_env(a)
            source = publish_source(gh, run_id, rev)
            allowed_runs = {run_id, source}
            staged = {}
            to_fetch = []
            for plat in PLATFORMS:
                art_id = os.environ.get(artifact_env(plat), "").strip()
                if not art_id:
                    result[plat] = "not handed off"
                    continue  # its stage was skipped or failed: no package this run
                into = os.path.join(work, plat)
                os.mkdir(into)
                to_fetch.append((plat, art_id, into))
            if to_fetch:
                with concurrent.futures.ThreadPoolExecutor(max_workers=min(5, len(to_fetch))) as pool:
                    futs = [(plat, pool.submit(fetch_artifact, gh, plat, art_id, rev, allowed_runs, into))
                            for plat, art_id, into in to_fetch]
                    for plat, fut in futs:
                        try:
                            staged[plat] = fut.result()
                        except Fail as e:
                            failed.append(plat)
                            result[plat] = f"failed: {e}"
                            warn("toolchain publish failed", f"{plat}: {e}")
                        except Exception as e:  # anything else about one platform never stops the others
                            failed.append(plat)
                            result[plat] = f"failed: unexpected {e.__class__.__name__}"
                            warn("toolchain publish failed", f"{plat}: unexpected {e.__class__.__name__}: {_SP.redact_text(str(e))}")
        if not staged and not failed:
            warn("toolchain publish", f"nothing staged for {rev} (every bootstrap job skipped or failed its stage)")
            return 1
        log(f"staged for {rev}: {', '.join(sorted(staged)) or 'none usable'}; missing: "
            f"{', '.join(p for p in PLATFORMS if p not in staged and p not in failed) or 'none'}")
        for plat in sorted(staged):
            pdir, name = staged[plat]
            try:
                check_staged(pdir, rev, plat, name)
                ok[plat] = pdir
            except Exception as e:  # Fail, or anything unexpected: this platform only
                failed.append(plat)
                result[plat] = f"failed: {e if isinstance(e, Fail) else 'unexpected ' + e.__class__.__name__}"
                warn("toolchain publish failed", f"{plat}: {e if isinstance(e, Fail) else f'unexpected {e.__class__.__name__}: {_SP.redact_text(str(e))}'}")
        if a.dry_run:
            log(f"dry run: {len(ok)} package(s) pass the static checks, nothing uploaded")
            return 1 if failed else 0
        if not ok:
            return 1 if failed else 0
        t_pub = time.time()
        to_publish = []
        rel, shared_assets = None, {}
        try:
            rel = get_release(gh, rev)
            shared_assets = list_assets(gh, rel)
            for plat in sorted(ok):
                state = _asset_state(shared_assets, rev, plat)
                if state.startswith("busy:"):
                    result[plat] = f"not published: {state.split(':', 1)[1]}"
                    notice("toolchain not published", f"{plat}: {state.split(':', 1)[1]}")
                else:
                    to_publish.append(plat)
            if rel is None and to_publish:
                rel = ensure_release(gh, rev)
                shared_assets = list_assets(gh, rel)
                still_ready = []
                for plat in to_publish:
                    state = _asset_state(shared_assets, rev, plat)
                    if state.startswith("busy:"):
                        result[plat] = f"not published: {state.split(':', 1)[1]}"
                        notice("toolchain not published", f"{plat}: {state.split(':', 1)[1]}")
                    else:
                        still_ready.append(plat)
                to_publish = still_ready
        except Exception as e:
            why_short = e if isinstance(e, Fail) else f"unexpected {e.__class__.__name__}"
            why = e if isinstance(e, Fail) else f"unexpected {e.__class__.__name__}: {_SP.redact_text(str(e))}"
            for plat in sorted(ok):
                if plat not in result:
                    failed.append(plat)
                    result[plat] = f"failed: {why_short}"
                    warn("toolchain publish failed", f"{plat}: {why} (downstream fetches of this commit miss and bootstrap from source)")
            return 1
        uploaded = {}
        if to_publish:
            def do_upload(plat):
                msgs = []
                info = _upload_platform(gh, rel, dict(shared_assets), rev, plat, ok[plat], say=msgs.append)
                return info, msgs

            with concurrent.futures.ThreadPoolExecutor(max_workers=min(5, len(to_publish))) as pool:
                futs = [(plat, pool.submit(do_upload, plat)) for plat in to_publish]
                for plat, fut in futs:
                    try:
                        info, msgs = fut.result()
                        for m in msgs:
                            log(m)
                        uploaded[plat] = info
                    except Exception as e:  # this platform only
                        failed.append(plat)
                        result[plat] = f"failed: {e if isinstance(e, Fail) else 'unexpected ' + e.__class__.__name__}"
                        why = e if isinstance(e, Fail) else f"unexpected {e.__class__.__name__}: {_SP.redact_text(str(e))}"
                        warn("toolchain publish failed", f"{plat}: {why} (downstream fetches of this commit miss and bootstrap from source)")
        verified = {}
        if uploaded:
            try:
                fresh_assets = list_assets(gh, rel)
            except Exception as e:
                why_short = e if isinstance(e, Fail) else f"unexpected {e.__class__.__name__}"
                why = e if isinstance(e, Fail) else f"unexpected {e.__class__.__name__}: {_SP.redact_text(str(e))}"
                for plat in sorted(uploaded):
                    failed.append(plat)
                    result[plat] = f"failed: {why_short}"
                    warn("toolchain publish failed", f"{plat}: {why} (downstream fetches of this commit miss and bootstrap from source)")
                return 1

            def do_verify(plat):
                archive, sha_name, want = uploaded[plat]
                msgs = []
                _verify_assets(fresh_assets, archive, sha_name, want, say=msgs.append)
                return msgs

            with concurrent.futures.ThreadPoolExecutor(max_workers=min(5, len(uploaded))) as pool:
                futs = [(plat, pool.submit(do_verify, plat)) for plat in sorted(uploaded)]
                for plat, fut in futs:
                    try:
                        for m in fut.result():
                            log(m)
                        verified[plat] = uploaded[plat][0]
                    except Exception as e:  # this platform only
                        failed.append(plat)
                        result[plat] = f"failed: {e if isinstance(e, Fail) else 'unexpected ' + e.__class__.__name__}"
                        why = e if isinstance(e, Fail) else f"unexpected {e.__class__.__name__}: {_SP.redact_text(str(e))}"
                        warn("toolchain publish failed", f"{plat}: {why} (downstream fetches of this commit miss and bootstrap from source)")
        for plat in sorted(verified):
            archive = verified[plat]
            try:
                pruned = prune(gh, fresh_assets, plat, a.keep, rev)
                result[plat] = "published"
                log(f"publish done in {time.time() - t_pub:.1f}s ({gh.calls} API calls, pruned {pruned} assets): "
                    f"https://github.com/{gh.repo}/releases/download/{release_tag(rev)}/{archive}")
            except Exception as e:  # this platform only
                failed.append(plat)
                result[plat] = f"failed: {e if isinstance(e, Fail) else 'unexpected ' + e.__class__.__name__}"
                why = e if isinstance(e, Fail) else f"unexpected {e.__class__.__name__}: {_SP.redact_text(str(e))}"
                warn("toolchain publish failed", f"{plat}: {why} (downstream fetches of this commit miss and bootstrap from source)")
        return 1 if failed else 0
    finally:
        _SP.remove_tree(work, "publisher work directory")
        if not a.dry_run:
            report_platforms(rev, result)


STAGE_ENV = "PION_TOOLCHAIN_STAGE_"


def stage_reason(plat, env=None):
    """What the platform's bootstrap job said of its stage step (its `reason` output, else the
    step's outcome), as toolchain-publish's environment carries it."""
    env = os.environ if env is None else env
    r = one_line(env.get(STAGE_ENV + plat.upper().replace("-", "_"), ""))
    return {"": "no stage (the bootstrap job did not reach its stage step)",
            "failure": "stage failed (an error or its watchdog: see the bootstrap job's log)",
            "cancelled": "stage cancelled", "skipped": "stage skipped"}.get(r, r)


def report_platforms(rev, result, env=None, say=None):
    """toolchain-publish's job summary: one row per platform (packaged by its bootstrap job, handed
    off to this job, published by this run) with why not, and a warning for every platform this
    run did not publish. A missing package is otherwise silent: every
    bootstrap job and this one stay green."""
    env = os.environ if env is None else env
    say = say or log
    # Only what this run knows: an earlier run of the same commit may have published a platform
    # this one did not (`status` says what the release has).
    rows = ["| platform | packaged | handed off | published by this run | why not |", "|---|---|---|---|---|"]
    for plat in PLATFORMS:
        stage = stage_reason(plat, env)
        got = result.get(plat, "not published (the publish step ended before it)")
        packaged = stage.startswith(("handed off", "not handed off"))
        handed = bool(env.get(artifact_env(plat), "").strip())
        if got == "published":
            why = ""
        elif handed:
            why = one_line(got)
        elif stage.startswith("handed off"):
            why = "packaged and handed to its artifact upload, which returned no artifact ID (that upload step failed)"
        else:
            why = stage
        yn = lambda b: "yes" if b else "no"
        rows.append(f"| {plat} | {yn(packaged or handed)} | {yn(handed)} | {yn(got == 'published')} | {why} |")
        if got != "published":
            say(f"::warning title=toolchain not published by this run::{plat}: {why}")
    path = env.get("GITHUB_STEP_SUMMARY", "")
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write(f"### Prebuilt toolchains of {rev}, this run\n\n" + "\n".join(rows) + "\n\n"
                    "Only this run: an earlier run of this commit may have published more "
                    "(`python3 .github/actions/setup-pion/setup-pion-ci.py status --rev <sha>`).\n\n")
    say("\n".join(rows))


def main(argv):
    take_token()
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    default_dist = os.path.join(os.environ["RUNNER_TEMP"], "pion-ci-toolchain") if os.environ.get("RUNNER_TEMP") else os.path.join(ROOT, "out", "ci-toolchain")
    s = sub.add_parser("stage")
    s.add_argument("--dist", default=default_dist)
    s.add_argument("--rev", default="", help="an assertion: must be the checked-out HEAD")
    s.add_argument("--pionc", required=True)
    s.add_argument("--out-dir", default=os.path.join(ROOT, "out"))
    s.add_argument("--dry-run", action="store_true")
    s.add_argument("--start-by", type=int, default=None, help="skip when the job is older than this (s; default per platform)")
    s.add_argument("--deadline-s", type=int, default=None, help="watchdog exit this long after JOB_START_EPOCH (default per platform)")
    q = sub.add_parser("publish")
    q.add_argument("--dist", default="", help="with --dry-run: check the packages of a local stage directory")
    q.add_argument("--keep", type=int, default=KEEP_PER_SHARD)
    for cmd in (q, sub.add_parser("discover-reuse")):
        cmd.add_argument("--repo", default="")
        cmd.add_argument("--api", default="")
    q.add_argument("--dry-run", action="store_true")
    q.add_argument("--deadline-s", type=int, default=DEADLINE, help="watchdog exit this long after JOB_START_EPOCH")
    a = p.parse_args(argv)
    if getattr(a, "rev", "") and not SHA_RE.fullmatch(a.rev):
        print(f"error: --rev must be a full 40-hex SHA, got {a.rev!r}", file=sys.stderr)
        return 2
    if getattr(a, "keep", 1) < 1:
        print("error: --keep must be >= 1", file=sys.stderr)
        return 2
    if a.cmd == "discover-reuse":
        return cmd_discover_reuse(a)
    try:
        rc = cmd_stage(a) if a.cmd == "stage" else cmd_publish(a)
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
