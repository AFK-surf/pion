#!/usr/bin/env python3
"""Org-wide Pion CI cache helper behind `.github/actions/setup-pion` (Python 3 stdlib only).

Subcommands (inputs arrive as `PION_SETUP_IN_*` environment variables set by action.yml;
GitHub `${{ inputs.* }}` values are never interpolated into shell code):

  restore      Optional Windows `unzip` shim, compute cache keys (delegating to
               `pionc cache key --json` when the toolchain supports it, else the built-in
               equivalent), create the cache dirs, export `PION_CACHE_DIR` and an explicit,
               decoupled `PION_GIT_CACHE_DIR`, and record keys/dirs in `GITHUB_ENV`/`GITHUB_OUTPUT`.
  record-hits  Persist the `actions/cache/restore` hit flags into `GITHUB_ENV` for `mode: save`.
  save         Default-branch, time-budget, key and hit guards; when a save is due, trim the
               cache (`pionc cache pack-ci --json`, else the built-in equivalent) and emit
               `save-cas`/`save-git` outputs for the `actions/cache/save` steps.
  unzip        Fail-closed `zipfile` replacement for `unzip` (installed by `restore`).
  fetch        Download the prebuilt toolchain `AFK-surf/pion`'s CI publishes for a commit
               (`<repo-url>/releases/download/ci-toolchains-<sha[0]>/pion-<sha>-<platform>.<ext>` + `.sha256`),
               verify the checksum, unpack it, self-test it and report a hit or a miss. Fail-open:
               any failure is a miss (exit 0) for the caller's own source bootstrap to take over.
  status       [--rev SHA] [--limit N] [--json]: which platforms have a published toolchain for
               a commit, or which of the newest main commits have all five (anonymous, bounded).
"""

import fnmatch
import glob
import hashlib
import json
import os
import platform
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
# Network and archive stdlib modules (`http.client`, `urllib.*`, `tarfile`, `zipfile`) are
# imported lazily inside the functions that need them so `restore` / `save` / `record-hits`
# avoid ~200 ms of unused import overhead on every CI invocation.

KEY_FIELDS = ("cas_key", "cas_lock_prefix", "cas_restore_prefix", "git_key", "git_restore_prefix")
INFO_FIELDS = ("os_arch", "pion_id", "cc_abi", "locks_hash")
SAFE_TOKEN_RE = re.compile(r"[^A-Za-z0-9._-]+")
# Purely transient CAS entries. `ssa/` is a primary artefact bucket (wasm32 units hit on
# `ssa/<key>.ssa`), so it is never trimmed.
# Mirrors `pionc cache pack-ci` (SPEC.md): per-process state that no later job can reuse.
CAS_TRANSIENT_DIRS = ("pins", "ssa_tmp", "ws_stage", "priv_obj", "inflight")
CAS_TRANSIENT_GLOBS = (".pion_ld.*", ".pion_ws.*", ".reaping.*")
GIT_TRANSIENT_DIRS = ("repos-v2", "repos", "trash")
CAS_LRU_BUCKETS = ("sig", "ssa", "obj", "bin", "testbin", "testmeta", "testres", "usig", "rt", "benchbin")


class SetupError(Exception):
    pass


def env(name: str, default: str = "") -> str:
    val = os.environ.get(name)
    return default if val is None else val


def inp(name: str, default: str = "") -> str:
    val = env("PION_SETUP_IN_" + name.upper().replace("-", "_")).strip()
    return val if val else default


def truthy(val: str) -> bool:
    return val.strip().lower() in ("1", "true", "yes", "on")


def log(msg: str):
    print(msg, flush=True)


def warn(msg: str):
    print(f"::warning title=setup-pion::{msg}", flush=True)


def append_kv(path_env: str, pairs):
    path = env(path_env)
    if not path:
        return
    with open(path, "a", encoding="utf-8") as f:
        for k, v in pairs:
            v = str(v)
            if "\n" in v or "\r" in v:
                raise SetupError(f"refusing to write multi-line value for {k} to {path_env}")
            f.write(f"{k}={v}\n")


def is_windows() -> bool:
    runner_os = env("RUNNER_OS")
    return runner_os.lower() == "windows" if runner_os else os.name == "nt"


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: str, h=None):
    h = h or hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h


def token(val: str) -> str:
    return SAFE_TOKEN_RE.sub("-", val).strip("-") or "none"


# ---------------------------------------------------------------------------
# Windows unzip shim
# ---------------------------------------------------------------------------

def unzip_main(argv) -> int:
    quiet = False
    overwrite = False
    dest = "."
    pos = []
    i = 0
    only_pos = False
    while i < len(argv):
        a = argv[i]
        if only_pos:
            pos.append(a)
        elif a == "--":
            only_pos = True
        elif a == "-d":
            if i + 1 >= len(argv):
                print("unzip-shim: -d requires a directory", file=sys.stderr)
                return 2
            dest = argv[i + 1]
            i += 1
        elif re.fullmatch(r"-[qo]+", a):
            quiet = quiet or "q" in a
            overwrite = overwrite or "o" in a
        elif a.startswith("-") and a != "-":
            print(f"unzip-shim: unsupported option {a!r} (supported: -q -o -d DIR --)", file=sys.stderr)
            return 2
        else:
            pos.append(a)
        i += 1
    if len(pos) != 1:
        print("unzip-shim: expected exactly one archive (member selection is unsupported)", file=sys.stderr)
        return 2
    archive = pos[0]
    root = os.path.realpath(dest)
    import zipfile

    try:
        with zipfile.ZipFile(archive) as zf:
            infos = zf.infolist()
            plan = []
            for info in infos:
                name = info.filename.replace("\\", "/")
                parts = [p for p in name.split("/") if p not in ("", ".")]
                mode = (info.external_attr >> 16) & 0xFFFF
                if (
                    name.startswith("/")
                    or re.match(r"^[A-Za-z]:", name)
                    or ".." in parts
                    or any(":" in p for p in parts)
                ):
                    print(f"unzip-shim: refusing unsafe path {info.filename!r}", file=sys.stderr)
                    return 3
                if stat.S_ISLNK(mode):
                    print(f"unzip-shim: refusing symlink entry {info.filename!r}", file=sys.stderr)
                    return 3
                if not parts:
                    continue
                target = os.path.realpath(os.path.join(root, *parts))
                try:
                    inside = os.path.commonpath([root, target]) == root
                except ValueError:
                    inside = False
                if not inside:
                    print(f"unzip-shim: refusing path outside destination {info.filename!r}", file=sys.stderr)
                    return 3
                plan.append((info, target, name.endswith("/")))
            for info, target, is_dir in plan:
                if is_dir:
                    os.makedirs(target, exist_ok=True)
                    continue
                if os.path.lexists(target) and not overwrite:
                    print(f"unzip-shim: {target} exists (pass -o to overwrite)", file=sys.stderr)
                    return 1
                os.makedirs(os.path.dirname(target), exist_ok=True)
                with zf.open(info) as src, open(target, "wb") as dst:
                    shutil.copyfileobj(src, dst)
                mode = (info.external_attr >> 16) & 0o777
                if mode & 0o111:
                    os.chmod(target, mode)
                if not quiet:
                    print(f"  inflating: {target}")
    except (OSError, zipfile.BadZipFile) as e:
        print(f"unzip-shim: {e}", file=sys.stderr)
        return 1
    return 0


def install_unzip_shim():
    if not is_windows():
        return
    if shutil.which("unzip"):
        log("setup-pion: unzip already on PATH")
        return
    shim_dir = os.path.join(env("RUNNER_TEMP") or os.getcwd(), "pion-unzip-shim")
    os.makedirs(shim_dir, exist_ok=True)
    script = os.path.join(shim_dir, "setup-pion-ci.py")
    shutil.copyfile(os.path.abspath(__file__), script)
    py = sys.executable
    # POSIX sh (Git Bash / MSYS2) accepts forward-slash Windows paths; cmd.exe gets native paths.
    sh_py = shlex.quote(py.replace("\\", "/"))
    sh_script = shlex.quote(script.replace("\\", "/"))
    with open(os.path.join(shim_dir, "unzip"), "w", encoding="utf-8", newline="\n") as f:
        f.write(f'#!/bin/sh\nexec {sh_py} {sh_script} unzip "$@"\n')
    os.chmod(os.path.join(shim_dir, "unzip"), 0o755)
    with open(os.path.join(shim_dir, "unzip.cmd"), "w", encoding="utf-8", newline="\r\n") as f:
        f.write(f'@"{py}" "{script}" unzip %*\n')
    append_kv_path(shim_dir)
    log(f"setup-pion: installed fail-closed unzip shim in {shim_dir}")


def append_kv_path(path_dir: str):
    gp = env("GITHUB_PATH")
    if gp:
        with open(gp, "a", encoding="utf-8") as f:
            f.write(path_dir + "\n")


# ---------------------------------------------------------------------------
# Cache keys
# ---------------------------------------------------------------------------

def which_or_file(p: str) -> str:
    """Resolve a path or bare command name (Windows: with or without `.exe`)."""
    if not p:
        return ""
    if os.path.isfile(p):
        return os.path.abspath(p)
    found = shutil.which(p)
    return os.path.abspath(found) if found else ""


def find_pionc() -> str:
    p = inp("pionc")
    if p:
        found = which_or_file(p)
        if not found:
            raise SetupError(f"pionc `{p}` does not exist")
        return found
    return which_or_file("pionc")


def find_sibling(pionc: str, env_name: str, names) -> str:
    p = env(env_name)
    if p and os.path.isfile(p):
        return p
    if pionc:
        d = os.path.dirname(pionc)
        for name in names:
            for cand in (os.path.join(d, name), os.path.join(d, "..", "lib", name)):
                if os.path.isfile(cand):
                    return cand
    return ""


def find_rt_lib(pionc: str) -> str:
    p = inp("rt-lib")
    if p:
        if not os.path.isfile(p):
            raise SetupError(f"rt-lib `{p}` does not exist")
        return p
    return find_sibling(pionc, "PION_RT_LIB", ("libpionrt.a",))


def find_simd_rt_lib(pionc: str) -> str:
    p = env("PION_RT_SIMD_LIB")
    if p in ("0", "none"):
        return ""
    if p:
        return p if os.path.isfile(p) else ""
    rt = find_rt_lib(pionc)
    if rt:
        cand = os.path.join(os.path.dirname(rt), "libpionrt_simd.a")
        if os.path.isfile(cand):
            return cand
    if pionc:
        d = os.path.dirname(pionc)
        for cand in (os.path.join(d, "libpionrt_simd.a"), os.path.join(d, "..", "lib", "libpionrt_simd.a")):
            if os.path.isfile(cand):
                return cand
    return ""


def resolve_locks(spec: str):
    out = []
    for pat in re.split(r"[\n,]+", spec):
        pat = pat.strip()
        if not pat:
            continue
        for m in sorted(glob.glob(pat, recursive=True)):
            norm = m.replace("\\", "/")
            if "/.git/" in "/" + norm or not os.path.isfile(m):
                continue
            if norm not in out:
                out.append(norm)
    return sorted(out)


def run_text(argv) -> str:
    try:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return ""
    return (r.stdout + r.stderr) if r.returncode == 0 else ""


def os_arch() -> str:
    """Same spelling as `pionc cache key` (`linux-x64`, `darwin-arm64`, `win32-x64`, ...)."""
    osn = (env("RUNNER_OS") or platform.system()).lower()
    osn = {"macos": "darwin", "windows": "win32"}.get(osn, osn)
    arch = (env("RUNNER_ARCH") or platform.machine()).lower()
    arch = {"x86_64": "x64", "amd64": "x64", "aarch64": "arm64"}.get(arch, arch)
    return token(f"{osn}-{arch}")


def cc_abi(cc: str) -> str:
    """Toolchain identity from `<cc> --version` (+ macOS SDK version); never runner ImageVersion."""
    try:
        argv = shlex.split(cc)
    except ValueError:
        argv = [cc]
    if not argv:
        return "cc-none"
    ver = run_text(argv + ["--version"])
    if not ver:
        warn(f"`{cc} --version` failed; cache key uses cc_abi=cc-none")
        return "cc-none"
    parts = [ver.strip()]
    if os_arch().startswith("darwin-"):
        parts.append("sdk=" + run_text(["xcrun", "--show-sdk-version"]).strip())
    return sha256_hex("\n".join(parts).encode())[:16]


def parse_refresh_hours(fallback: str = "24") -> int:
    raw = inp("refresh-hours") or fallback.strip() or "24"
    if not re.fullmatch(r"[0-9]+", raw) or int(raw) not in (1, 2, 3, 4, 6, 8, 12, 24):
        raise SetupError(f"refresh-hours must divide 24 (1, 2, 3, 4, 6, 8, 12 or 24), got {raw!a}")
    return int(raw)


def utc_bucket(refresh_hours=None) -> str:
    now_raw = env("PION_SETUP_NOW").strip()
    if now_raw and not re.fullmatch(r"[0-9]+", now_raw):
        raise SetupError(f"PION_SETUP_NOW must be a Unix timestamp, got {now_raw!a}")
    try:
        tm = time.gmtime(int(now_raw)) if now_raw else time.gmtime()
    except (OverflowError, OSError, ValueError) as exc:
        raise SetupError(f"PION_SETUP_NOW is out of range: {now_raw!a}") from exc
    day = env("PION_SETUP_UTC_DAY").strip()
    if day:
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", day):
            raise SetupError(f"PION_SETUP_UTC_DAY must be YYYY-MM-DD, got {day!a}")
    else:
        day = time.strftime("%Y-%m-%d", tm)
    hours = parse_refresh_hours() if refresh_hours is None else refresh_hours
    if hours == 24:
        return day
    bucket_h = (tm.tm_hour // hours) * hours
    return f"{day}-h{bucket_h:02d}"


def finish_keys(prefix: str, base: dict, git_cache: bool = True, refresh_hours=None) -> dict:
    """CAS: one snapshot per lock state per UTC bucket (daily by default), restored by the exact lock
    prefix first, then by the toolchain prefix. Git: one snapshot per lock state (empty when
    git_cache is False)."""
    git_prefix = f"{prefix}-git-{base['os_arch']}-"
    out = dict(base)
    out["cas_lock_prefix"] = f"{base['key']}-"
    out["cas_key"] = f"{base['key']}-{utc_bucket(refresh_hours=refresh_hours)}"
    out["cas_restore_prefix"] = base["restore_prefix"]
    out["git_key"] = f"{git_prefix}{base['locks_hash']}" if git_cache else ""
    out["git_restore_prefix"] = git_prefix if git_cache else ""
    return out


def resolve_pion_id(pion_id_in: str, pion_rev_in: str) -> str:
    if pion_rev_in:
        rev = normalize_rev(pion_rev_in)
        if not TOOLCHAIN_SHA_RE.fullmatch(rev):
            raise SetupError(f"pion-rev `{pion_rev_in}` must be a full 40-hex commit SHA")
        if pion_id_in and token(pion_id_in)[:40].lower() != rev:
            raise SetupError(f"pion-id `{pion_id_in}` conflicts with pion-rev `{rev}`")
        return rev
    return pion_id_in


def builtin_keys(
    pionc: str,
    slot: str,
    prefix: str,
    locks,
    cc: str,
    pion_id_in: str = "",
    cas_prefix: str = "",
    git_cache: bool = True,
    refresh_hours=None,
):
    if not cas_prefix:
        cas_prefix = f"{prefix}-cas" if git_cache else f"{prefix}-cas.nogit"
    if pion_id_in:
        pion_id = token(pion_id_in)[:40]
    else:
        if not pionc:
            raise SetupError("no `pionc` found (set `pionc:`, `pion-id:` or `pion-rev:`) to derive the CAS cache key")
        lines = [f"pionc\t{sha256_file(pionc).hexdigest()}"]
        for label, path in (
            ("qbe", find_sibling(pionc, "PION_QBE", ("qbe", "qbe.exe"))),
            ("libpionrt.a", find_rt_lib(pionc)),
            ("libpionrt_simd.a", find_simd_rt_lib(pionc)),
        ):
            if path:
                lines.append(f"{label}\t{sha256_file(path).hexdigest()}")
        pion_id = sha256_hex("\n".join(lines).encode())[:16]
    lh = hashlib.sha256()
    for p in locks:
        lh.update(p.encode() + b"\0")
        sha256_file(p, lh)
        lh.update(b"\0")
    locks_hash = lh.hexdigest()[:16] if locks else "none"
    oa = os_arch()
    abi = cc_abi(cc)
    restore_prefix = f"{cas_prefix}-{slot}-{oa}-{pion_id}-{abi}-"
    return finish_keys(
        prefix,
        {
            "os_arch": oa,
            "pion_id": pion_id,
            "cc_abi": abi,
            "locks_hash": locks_hash,
            "key": f"{restore_prefix}{locks_hash}",
            "restore_prefix": restore_prefix,
        },
        git_cache=git_cache,
        refresh_hours=refresh_hours,
    )


def pionc_keys(pionc: str, slot: str, prefix: str, locks, cc_in: str, cas_prefix: str = "", git_cache: bool = True, refresh_hours=None):
    """`pionc cache key --json` (SPEC.md): {"ok":true,...,"os_arch","locks_hash","key","restore_prefix"}."""
    if not pionc:
        return None
    if not cas_prefix:
        cas_prefix = f"{prefix}-cas" if git_cache else f"{prefix}-cas.nogit"
    argv = [pionc, "cache", "key", "--slot", slot, "--prefix", cas_prefix]
    if locks:
        argv += ["--locks", ",".join(locks)]
    if cc_in:
        argv += ["--cc", cc_in]
    argv.append("--json")
    child_env = dict(os.environ)
    rt = inp("rt-lib")
    if rt:
        child_env["PION_RT_LIB"] = os.path.abspath(rt)
    try:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=60, env=child_env)
    except (OSError, subprocess.SubprocessError):
        return None
    if r.returncode != 0:
        return None
    lines = [ln for ln in r.stdout.splitlines() if ln.strip()]
    try:
        doc = json.loads(lines[-1]) if lines else None
    except ValueError:
        doc = None
    need = ("key", "restore_prefix", "os_arch", "locks_hash")
    if (
        not isinstance(doc, dict)
        or doc.get("ok") is not True
        or not all(isinstance(doc.get(k), str) and doc.get(k) and "\n" not in doc[k] for k in need)
    ):
        warn("`pionc cache key --json` returned no usable key/restore_prefix/os_arch/locks_hash; using built-in keys")
        return None
    return finish_keys(
        prefix,
        {k: doc.get(k) for k in INFO_FIELDS + ("key", "restore_prefix")},
        git_cache=git_cache,
        refresh_hours=refresh_hours,
    )


def compute_keys(
    slot: str,
    prefix: str,
    locks,
    cc_in: str,
    pionc: str,
    git_cache: bool,
    pion_id_in: str = "",
    refresh_hours=None,
):
    # Separate fixed literal (`-cas-` vs `-cas.nogit-`) prevents cross-prefix hits in either direction.
    cas_prefix = f"{prefix}-cas" if git_cache else f"{prefix}-cas.nogit"
    keys = None
    # `pion-id:` / `pion-rev:` and `cc: none` have no `pionc cache key` equivalent: keep them on the built-in keys.
    if not pion_id_in and cc_in.lower() != "none":
        keys = pionc_keys(
            pionc,
            slot,
            prefix,
            locks,
            cc_in,
            cas_prefix=cas_prefix,
            git_cache=git_cache,
            refresh_hours=refresh_hours,
        )
    source = "pionc"
    if keys is None:
        cc = cc_in or env("CC") or "cc"
        keys = builtin_keys(
            pionc,
            slot,
            prefix,
            locks,
            "" if cc.lower() == "none" else cc,
            pion_id_in=pion_id_in,
            cas_prefix=cas_prefix,
            git_cache=git_cache,
            refresh_hours=refresh_hours,
        )
        source = "builtin"
    return keys, source


def default_dir(input_name: str, env_name: str, leaf: str) -> str:
    d = inp(input_name) or env(env_name)
    if not d:
        d = os.path.join(env("RUNNER_TEMP") or os.path.join(os.path.expanduser("~"), ".cache"), leaf)
    return os.path.abspath(os.path.expanduser(d))


def ensure_disjoint_dirs(cas_dir: str, git_dir: str) -> None:
    a = os.path.normcase(os.path.realpath(cas_dir))
    b = os.path.normcase(os.path.realpath(git_dir))
    try:
        common = os.path.commonpath([a, b])
    except ValueError:
        return
    if common in (a, b):
        raise SetupError("cas-dir and git-dir must be disjoint (neither equal nor nested)")


def cmd_restore() -> int:
    if truthy(inp("win-unzip-shim", "false")):
        install_unzip_shim()
    git_cache = truthy(inp("git-cache", "true"))
    slot = token(inp("slot") or env("GITHUB_JOB") or "ci")
    prefix = token(inp("prefix", "pion"))
    refresh_hours = parse_refresh_hours()
    locks = resolve_locks(inp("locks", "**/pion.lock"))
    cc_in = inp("cc")
    pion_id_in = resolve_pion_id(inp("pion-id"), inp("pion-rev"))
    pionc = find_pionc()
    keys, source = compute_keys(
        slot,
        prefix,
        locks,
        cc_in,
        pionc,
        git_cache,
        pion_id_in=pion_id_in,
        refresh_hours=refresh_hours,
    )
    cas_dir = default_dir("cas-dir", "PION_CACHE_DIR", "pion-cas")
    # Resolved independently of PION_CACHE_DIR: pionc falls back to $PION_CACHE_DIR/git only when
    # PION_GIT_CACHE_DIR is unset, so a later PION_CACHE_DIR override would orphan the restored git cache
    # (or pollute PION_CACHE_DIR when git-cache is disabled).
    git_dir = default_dir("git-dir", "PION_GIT_CACHE_DIR", "pion-git")
    ensure_disjoint_dirs(cas_dir, git_dir)
    os.makedirs(cas_dir, exist_ok=True)
    os.makedirs(git_dir, exist_ok=True)
    log(f"setup-pion: keys from {source} (git-cache={str(git_cache).lower()}): " + json.dumps({k: keys.get(k) for k in KEY_FIELDS + INFO_FIELDS}))
    log(f"setup-pion: PION_CACHE_DIR={cas_dir} PION_GIT_CACHE_DIR={git_dir} locks={locks}")
    env_pairs = [
        ("PION_CACHE_DIR", cas_dir),
        ("PION_GIT_CACHE_DIR", git_dir),
        ("PION_SETUP_CAS_DIR", cas_dir),
        ("PION_SETUP_GIT_DIR", git_dir),
        ("PION_SETUP_CAS_KEY", keys["cas_key"]),
        ("PION_SETUP_GIT_KEY", keys["git_key"]),
        ("PION_SETUP_GIT_CACHE", "true" if git_cache else "false"),
        ("PION_SETUP_SLOT", slot),
        ("PION_SETUP_PREFIX", prefix),
        ("PION_SETUP_REFRESH_HOURS", str(refresh_hours)),
        ("PION_SETUP_CC", cc_in),
        ("PION_SETUP_LOCKS", ",".join(locks)),
        ("PION_SETUP_PIONC", pionc),
        ("PION_SETUP_KEY_SOURCE", source),
    ]
    if not re.fullmatch(r"\d+", env("JOB_START_EPOCH").strip()):
        # Budget fallback for jobs without the Pion timing profile: restore runs near the job start.
        env_pairs.append(("PION_SETUP_START_EPOCH", str(int(env("PION_SETUP_NOW") or time.time()))))
    # `working-set: true` keeps only the CAS rows used after this moment.
    env_pairs.append(("PION_SETUP_RESTORE_EPOCH", str(int(env("PION_SETUP_NOW") or time.time()))))
    append_kv("GITHUB_ENV", env_pairs)
    append_kv(
        "GITHUB_OUTPUT",
        [
            ("cas-dir", cas_dir),
            ("git-dir", git_dir),
            ("cas-key", keys["cas_key"]),
            ("cas-lock-prefix", keys["cas_lock_prefix"]),
            ("cas-restore-prefix", keys["cas_restore_prefix"]),
            ("git-key", keys["git_key"]),
            ("git-restore-prefix", keys["git_restore_prefix"]),
            ("git-cache", "true" if git_cache else "false"),
            ("key-source", source),
        ],
    )
    return 0


def cmd_record_hits() -> int:
    cas_hit = "true" if env("PION_SETUP_CAS_HIT_RAW") == "true" else "false"
    git_hit = "true" if env("PION_SETUP_GIT_HIT_RAW") == "true" else "false"
    log(f"setup-pion: cas-hit={cas_hit} git-hit={git_hit}")
    append_kv("GITHUB_ENV", [("PION_SETUP_CAS_HIT", cas_hit), ("PION_SETUP_GIT_HIT", git_hit)])
    append_kv("GITHUB_OUTPUT", [("cas-hit", cas_hit), ("git-hit", git_hit)])
    return 0


# ---------------------------------------------------------------------------
# Save: guards + pack
# ---------------------------------------------------------------------------

def tree_bytes(path: str) -> int:
    total = 0
    for dp, dns, fns in os.walk(path):
        for fn in fns:
            try:
                st = os.lstat(os.path.join(dp, fn))
            except OSError:
                continue
            if stat.S_ISREG(st.st_mode):
                total += st.st_size
    return total


def rm_any(path: str):
    try:
        st = os.lstat(path)
    except OSError:
        return
    if stat.S_ISDIR(st.st_mode):
        shutil.rmtree(path, ignore_errors=True)
    else:
        try:
            os.unlink(path)
        except OSError:
            pass


def is_transient_name(name: str) -> bool:
    return ".tmp." in name or any(fnmatch.fnmatch(name, g) for g in CAS_TRANSIENT_GLOBS)


def remove_transient_children(d: str) -> None:
    """Drop `*.tmp.*` / `.pion_ld.*` / `.pion_ws.*` / `.reaping.*` entries directly inside `d`."""
    try:
        names = os.listdir(d)
    except OSError:
        return
    for name in names:
        if is_transient_name(name):
            rm_any(os.path.join(d, name))


def lru_evict(cas_dir: str, max_bytes: int) -> int:
    files = []
    total = tree_bytes(cas_dir)
    if total <= max_bytes:
        return 0
    for bucket in CAS_LRU_BUCKETS:
        bdir = os.path.join(cas_dir, bucket)
        for dp, _, fns in os.walk(bdir):
            for fn in fns:
                p = os.path.join(dp, fn)
                try:
                    st = os.lstat(p)
                except OSError:
                    continue
                if stat.S_ISREG(st.st_mode):
                    files.append((st.st_mtime, p, st.st_size))
    files.sort()
    evicted = 0
    for _, p, size in files:
        if total <= max_bytes:
            break
        rm_any(p)
        total -= size
        evicted += 1
    return evicted


def pack_git_tree(git_dir: str) -> None:
    for d in GIT_TRANSIENT_DIRS:
        rm_any(os.path.join(git_dir, d))
    # Only top-level leftovers: never walk into checked-out dependency sources.
    for d in (git_dir, os.path.join(git_dir, "checkouts"), os.path.join(git_dir, "sparse")):
        remove_transient_children(d)


def builtin_pack(
    cas_dir: str,
    git_dir: str,
    drop_ssa: bool,
    drop_testbin: bool,
    drop_bin: bool,
    max_mb: int,
    git_cache: bool = True,
):
    before = {"cas": tree_bytes(cas_dir), "git": tree_bytes(git_dir) if git_cache else 0}
    if os.path.isdir(cas_dir):
        for d in CAS_TRANSIENT_DIRS:
            rm_any(os.path.join(cas_dir, d))
        if drop_ssa:
            # Keep `.syms` and `.reach` sidecars (like `pionc cache pack-ci`):
            # `--profile` builds recompile every cached unit without `.syms`, and
            # reachability-filtered test runs re-emit SSA without `.reach`.
            ssa_dir = os.path.join(cas_dir, "ssa")
            if os.path.isdir(ssa_dir) and not os.path.islink(ssa_dir):
                for name in os.listdir(ssa_dir):
                    keep = (
                        not name.startswith(".")
                        and not is_transient_name(name)
                        and name.endswith((".syms", ".reach"))
                    )
                    if not keep:
                        rm_any(os.path.join(ssa_dir, name))
                try:
                    os.rmdir(ssa_dir)
                except OSError:
                    pass
            else:
                rm_any(ssa_dir)
        if drop_testbin:
            # Like `pionc cache pack-ci --drop-testbin`: drop linked test
            # executables, keep reusable `testbin/*.o`, `testbin/*.reach` and
            # `testmeta/` entries (excluding transient and `uctmp_*` files).
            tb_dir = os.path.join(cas_dir, "testbin")
            if os.path.isdir(tb_dir) and not os.path.islink(tb_dir):
                for name in os.listdir(tb_dir):
                    keep = (
                        not name.startswith(".")
                        and not name.startswith("uctmp_")
                        and not is_transient_name(name)
                        and name.endswith((".o", ".reach"))
                    )
                    if not keep:
                        rm_any(os.path.join(tb_dir, name))
                try:
                    os.rmdir(tb_dir)
                except OSError:
                    pass
            else:
                rm_any(tb_dir)
        if drop_bin:
            rm_any(os.path.join(cas_dir, "bin"))
        remove_transient_children(cas_dir)
        for bucket in CAS_LRU_BUCKETS:
            remove_transient_children(os.path.join(cas_dir, bucket))
        if git_cache and os.path.isdir(os.path.join(cas_dir, "git")):
            pack_git_tree(os.path.join(cas_dir, "git"))
    if git_cache and os.path.isdir(git_dir):
        pack_git_tree(git_dir)
    evicted = lru_evict(cas_dir, max_mb * 1024 * 1024) if max_mb > 0 and os.path.isdir(cas_dir) else 0
    after = {"cas": tree_bytes(cas_dir), "git": tree_bytes(git_dir) if git_cache else 0}
    return {"source": "builtin", "before_bytes": before, "after_bytes": after, "lru_evicted_files": evicted}


def _pack_ci_error_detail(r) -> str:
    for stream in (r.stdout, r.stderr):
        lines = [ln.strip() for ln in (stream or "").splitlines() if ln.strip()]
        if not lines:
            continue
        last = lines[-1]
        try:
            doc = json.loads(last)
            if isinstance(doc, dict) and isinstance(doc.get("error"), str) and doc["error"].strip():
                return doc["error"].strip()
        except ValueError:
            pass
        return last
    return f"exited {r.returncode}"


def pionc_pack(
    pionc,
    cas_dir,
    git_dir,
    locks,
    drop_ssa,
    drop_testbin,
    drop_bin,
    max_mb,
    used_since=None,
    git_cache=True,
    drop_testmeta=False,
    drop_testres=False,
    drop_reachfp=False,
    drop_cstub=False,
):
    strict_flags = [
        flag
        for flag, enabled in (
            ("--drop-testmeta", drop_testmeta),
            ("--drop-testres", drop_testres),
            ("--drop-reachfp", drop_reachfp),
            ("--drop-cstub", drop_cstub),
        )
        if enabled
    ]
    pionc = which_or_file(pionc)
    if not pionc:
        return None, "`pionc` not found"
    nogit_tmp = ""
    try:
        argv = [pionc, "cache", "pack-ci", "--cache-dir", cas_dir]
        if git_cache:
            argv += ["--git-dir", git_dir]
            if locks:
                argv += ["--locks", ",".join(locks)]
        else:
            # Point pack-ci at an absent path outside cas_dir so it never packs or prunes git_dir.
            nogit_tmp = tempfile.mkdtemp(prefix="pion-nogit-")
            argv += ["--git-dir", os.path.join(nogit_tmp, "disabled")]
        if drop_ssa:
            argv.append("--drop-ssa")
        if drop_testbin:
            argv.append("--drop-testbin")
        if drop_testmeta:
            argv.append("--drop-testmeta")
        if drop_testres:
            argv.append("--drop-testres")
        if drop_reachfp:
            argv.append("--drop-reachfp")
        if drop_cstub:
            argv.append("--drop-cstub")
        if drop_bin:
            argv.append("--drop-bin")
        if used_since is not None:
            argv += ["--used-since", str(used_since)]
        if max_mb > 0:
            argv += ["--max-mb", str(max_mb)]
        argv.append("--json")
        try:
            r = subprocess.run(argv, capture_output=True, text=True, timeout=120)
        except (OSError, subprocess.SubprocessError) as e:
            return None, f"`pionc cache pack-ci` failed to run: {e.__class__.__name__}: {e}"
    finally:
        if nogit_tmp:
            shutil.rmtree(nogit_tmp, ignore_errors=True)
    if r.returncode != 0:
        detail = _pack_ci_error_detail(r)
        if not strict_flags:
            warn(f"`pionc cache pack-ci` exited {r.returncode}; using the built-in pack")
        return None, detail
    lines = [ln for ln in r.stdout.splitlines() if ln.strip()]
    try:
        doc = json.loads(lines[-1]) if lines else None
    except ValueError:
        doc = None
    if not isinstance(doc, dict) or doc.get("ok") is not True:
        detail = _pack_ci_error_detail(r)
        if not strict_flags:
            warn("`pionc cache pack-ci --json` did not report ok; using the built-in pack")
        return None, detail
    return {"source": "pionc", "report": doc}, ""


def skip_empty_git(save_cas: bool, save_git: bool, git_dir: str, reason: str):
    if save_git and (not os.path.isdir(git_dir) or tree_bytes(git_dir) == 0):
        save_git = False
        log(f"setup-pion: git cache dir empty; skipping git cache save ({git_dir})")
        if not save_cas:
            reason = "exact CAS hit and git cache dir empty"
    return save_git, reason


def cmd_save() -> int:
    env_cas_key = env("PION_SETUP_CAS_KEY").strip()
    env_git_key = env("PION_SETUP_GIT_KEY").strip()
    env_cas_dir = env("PION_SETUP_CAS_DIR").strip()
    env_git_dir = env("PION_SETUP_GIT_DIR").strip()
    git_cache = (env("PION_SETUP_GIT_CACHE", "true") != "false") and truthy(inp("git-cache", "true"))
    pion_rev_in = inp("pion-rev")
    pion_id_raw = inp("pion-id")
    pionc = inp("pionc") or env("PION_SETUP_PIONC")
    cas_lock_prefix = ""
    cas_restore_prefix = ""
    key_source = env("PION_SETUP_KEY_SOURCE")
    if pion_rev_in or pion_id_raw:
        pion_id_in = resolve_pion_id(pion_id_raw, pion_rev_in)
        slot = token(inp("slot") or env("PION_SETUP_SLOT") or env("GITHUB_JOB") or "ci")
        prefix = token(inp("prefix") or env("PION_SETUP_PREFIX") or "pion")
        refresh_hours = parse_refresh_hours(env("PION_SETUP_REFRESH_HOURS"))
        locks_in = inp("locks")
        if locks_in:
            locks = resolve_locks(locks_in)
        elif env_cas_key or "PION_SETUP_LOCKS" in os.environ:
            locks = [p for p in env("PION_SETUP_LOCKS").split(",") if p]
        else:
            locks = resolve_locks("**/pion.lock")
        cc_in = inp("cc") or env("PION_SETUP_CC")
        pionc_resolved = find_pionc() if inp("pionc") else which_or_file(pionc)
        keys, key_source = compute_keys(
            slot,
            prefix,
            locks,
            cc_in,
            pionc_resolved,
            git_cache,
            pion_id_in=pion_id_in,
            refresh_hours=refresh_hours,
        )
        cas_key = keys["cas_key"]
        cas_lock_prefix = keys["cas_lock_prefix"]
        cas_restore_prefix = keys["cas_restore_prefix"]
        git_key = keys["git_key"]
        cas_dir = default_dir("cas-dir", "PION_SETUP_CAS_DIR", "pion-cas") if (inp("cas-dir") or env_cas_dir) else default_dir("cas-dir", "PION_CACHE_DIR", "pion-cas")
        git_dir = default_dir("git-dir", "PION_SETUP_GIT_DIR", "pion-git") if (inp("git-dir") or env_git_dir) else default_dir("git-dir", "PION_GIT_CACHE_DIR", "pion-git")
        ensure_disjoint_dirs(cas_dir, git_dir)
        if pionc_resolved:
            pionc = pionc_resolved
        log(f"setup-pion: save keys from {key_source} (git-cache={str(git_cache).lower()}): cas-key={cas_key} git-key={git_key}")
    else:
        cas_key = env_cas_key
        git_key = env_git_key if git_cache else ""
        cas_dir = env_cas_dir
        git_dir = env_git_dir
        locks = [p for p in env("PION_SETUP_LOCKS").split(",") if p]
        if not (cas_key and cas_dir and (not git_cache or (git_key and git_dir))):
            raise SetupError(
                "no cache keys/dirs in the environment: run `setup-pion` with `mode: restore` earlier in this job"
            )
        if git_dir:
            ensure_disjoint_dirs(cas_dir, git_dir)
    default_branch = inp("default-branch") or "main"
    ref = env("GITHUB_REF")
    reason = ""
    if not (truthy(inp("save-on-pr", "false")) or ref == f"refs/heads/{default_branch}"):
        reason = f"ref {ref or '<unset>'} is not refs/heads/{default_branch} (save-on-pr=false)"
    if not reason:
        start = env("JOB_START_EPOCH").strip()
        if not re.fullmatch(r"\d+", start):
            start = env("PION_SETUP_START_EPOCH").strip()
            if re.fullmatch(r"\d+", start):
                log("setup-pion: JOB_START_EPOCH unset; budget measured from the restore step")
        timeout_s = inp("job-timeout-s", "180")
        reserve_s = inp("save-reserve-s", "35")
        if not (re.fullmatch(r"\d+", start) and re.fullmatch(r"\d+", timeout_s) and re.fullmatch(r"\d+", reserve_s)):
            reason = "JOB_START_EPOCH/PION_SETUP_START_EPOCH, job-timeout-s or save-reserve-s missing or not integers"
            warn(f"skip cache save: {reason}")
        else:
            remaining = int(start) + int(timeout_s) - int(env("PION_SETUP_NOW") or time.time())
            if remaining < int(reserve_s):
                reason = f"only {remaining}s of the {timeout_s}s job budget left (< save-reserve-s {reserve_s})"
    rekeyed_cas = cas_key != env_cas_key
    rekeyed_git = git_cache and git_key != env_git_key
    cas_already_hit = (not reason) and (not rekeyed_cas) and (env("PION_SETUP_CAS_HIT") == "true")
    save_cas = not reason and (rekeyed_cas or env("PION_SETUP_CAS_HIT") != "true")
    save_git = git_cache and not reason and (rekeyed_git or env("PION_SETUP_GIT_HIT") != "true")
    # Save partial pre-warms (`--no-run` / `early-save`) under `<cas_key>-seed` so a later full
    # run in the same bucket restores it by prefix (`cas-hit=false`) and saves the full `<cas_key>`.
    if truthy(inp("partial", "false")) and not cas_already_hit and not cas_key.endswith("-seed"):
        cas_key = f"{cas_key}-seed"
    if not reason and not (save_cas or save_git):
        reason = "exact CAS hit (git-cache disabled)" if not git_cache else "exact cache hit for both caches"
    if not git_cache and save_cas and os.path.lexists(os.path.join(cas_dir, "git")):
        reason = "nested git/ inside cas-dir while git-cache=false; refusing to save CAS"
        save_cas = False
        save_git = False
        warn(f"skip cache save: {reason}")
    # A repo with no git dependencies would otherwise upload an empty `PION_GIT_CACHE_DIR`
    # entry; checked before packing too, so a CAS hit with an empty git dir packs nothing.
    if git_cache:
        save_git, reason = skip_empty_git(save_cas, save_git, git_dir, reason)
    if save_cas or save_git:
        max_mb_s = inp("max-mb", "0")
        if not re.fullmatch(r"\d+", max_mb_s):
            raise SetupError(f"max-mb must be a non-negative integer, got {max_mb_s!r}")
        drop_ssa = truthy(inp("drop-ssa", "false"))
        drop_testbin = truthy(inp("drop-testbin", "false"))
        drop_testmeta = truthy(inp("drop-testmeta", "false"))
        drop_testres = truthy(inp("drop-testres", "false"))
        drop_reachfp = truthy(inp("drop-reachfp", "false"))
        drop_cstub = truthy(inp("drop-cstub", "false"))
        drop_bin = truthy(inp("drop-bin", "false"))
        strict_flags = [
            flag
            for flag, enabled in (
                ("--drop-testmeta", drop_testmeta),
                ("--drop-testres", drop_testres),
                ("--drop-reachfp", drop_reachfp),
                ("--drop-cstub", drop_cstub),
            )
            if enabled
        ]
        used_since = None
        if truthy(inp("working-set", "false")):
            for name in ("PION_SETUP_RESTORE_EPOCH", "JOB_START_EPOCH"):
                v = env(name).strip()
                if re.fullmatch(r"\d+", v):
                    used_since = int(v)
                    break
            if used_since is None:
                warn("working-set: no PION_SETUP_RESTORE_EPOCH or JOB_START_EPOCH; keeping the whole CAS")
        report, pack_err = pionc_pack(
            pionc,
            cas_dir,
            git_dir,
            locks,
            drop_ssa,
            drop_testbin,
            drop_bin,
            int(max_mb_s),
            used_since,
            git_cache=git_cache,
            drop_testmeta=drop_testmeta,
            drop_testres=drop_testres,
            drop_reachfp=drop_reachfp,
            drop_cstub=drop_cstub,
        )
        if report is None:
            if strict_flags:
                detail = pack_err.replace("\n", " ").replace("\r", " ").strip()
                reason = f"strict drop policy ({', '.join(strict_flags)}) could not be enforced: {detail}"
                save_cas = False
                save_git = False
                warn(f"skip cache save: {reason}")
            else:
                if used_since is not None:
                    # Only `pionc cache pack-ci` knows which rows a run used (`index.tsv`);
                    # file times would be a guess, so the fallback keeps the whole CAS.
                    warn("working-set: `pionc cache pack-ci` unavailable; the built-in pack keeps the whole CAS")
                report = builtin_pack(cas_dir, git_dir, drop_ssa, drop_testbin, drop_bin, int(max_mb_s), git_cache=git_cache)
        if report is not None:
            log("setup-pion: pack " + json.dumps(report, sort_keys=True))
            # Again after packing, which drops transient git state (`repos-v2/`, ...).
            if git_cache:
                save_git, reason = skip_empty_git(save_cas, save_git, git_dir, reason)
    if reason:
        log(f"setup-pion: skip cache save: {reason}")
    else:
        log(f"setup-pion: save cas={save_cas} ({cas_key}) git={save_git} ({git_key})")
    append_kv(
        "GITHUB_OUTPUT",
        [
            ("save-cas", "true" if save_cas else "false"),
            ("save-git", "true" if save_git else "false"),
            ("cas-dir", cas_dir),
            ("git-dir", git_dir),
            ("cas-key", cas_key),
            ("cas-lock-prefix", cas_lock_prefix),
            ("cas-restore-prefix", cas_restore_prefix),
            ("git-key", git_key),
            ("git-cache", "true" if git_cache else "false"),
            ("key-source", key_source),
            ("skip-reason", reason),
        ],
    )
    if truthy(inp("require-save", "false")) and not save_cas:
        if cas_already_hit:
            log(f"setup-pion: require-save=true satisfied by exact CAS hit ({cas_key})")
        else:
            raise SetupError(f"require-save=true but CAS save was skipped: {reason or 'unknown reason'}")
    return 0


# ---------------------------------------------------------------------------
# Prebuilt toolchain (fetch, status)
# ---------------------------------------------------------------------------

TOOLCHAIN_REPO_URL = "https://github.com/AFK-surf/pion"
# `AFK-surf/pion`'s CI uploads its main commits' toolchains to the prerelease named by the
# commit's first hex digit, `ci-toolchains-0` ... `ci-toolchains-f` (scripts/ci-toolchain.py:
# SHARDS / KEEP_PER_SHARD). fetch takes only these per-commit packages (a full commit SHA), no
# release tags: one package format, one identity rule.
TOOLCHAIN_RELEASE_PREFIX = "ci-toolchains-"
# `<os>-<arch>` as scripts/package-release.sh names its archives.
TOOLCHAIN_PLATFORMS = ("darwin-arm64", "linux-arm64", "linux-x86_64", "windows-arm64", "windows-x86_64")
# The `target` a platform's pionc reports in `pionc --version --json` (compiler/src/cli/main.pion
# drv_host_native_target / drv_windows_host_target, with no PION_TARGET set).
TOOLCHAIN_TARGETS = {
    "darwin-arm64": "arm64_apple",
    "linux-arm64": "arm64",
    "linux-x86_64": "amd64_sysv",
    "windows-arm64": "arm64_win",
    "windows-x86_64": "amd64_win",
}
TOOLCHAIN_SHA_RE = re.compile(r"[0-9a-f]{40}")
TOOLCHAIN_MAX_ARCHIVE = 256 << 20
TOOLCHAIN_SHA_MAX = 4096  # a `.sha256` sidecar is one line; anything longer is refused unread
TOOLCHAIN_MAX_UNPACKED = 1 << 30
TOOLCHAIN_MAX_MEMBERS = 20000
# Names Windows cannot create (any extension), and characters it refuses in a path component.
WIN_RESERVED_RE = re.compile(r"(con|prn|aux|nul|com[0-9]|lpt[0-9]|conin\$|conout\$)(\..*)?", re.IGNORECASE)
WIN_BAD_CHARS_RE = re.compile(r'[<>:"|?*\x00-\x1f]')
# Variables that point a pionc at another toolchain's pieces: the self-test runs without them.
SELFTEST_KEEP_ENV = ("PION_WIN_ABI", "PION_JOBS")


class ToolchainMiss(Exception):
    """The prebuilt toolchain cannot be used; `warn` marks a miss worth a warning (not a plain 404)."""

    def __init__(self, reason: str, warn: bool = False):
        super().__init__(reason)
        self.reason = reason
        self.warn = warn


def popen_group(argv, **kw):
    """Start a child whose whole process tree `kill_tree` can kill, even after the child itself
    has exited: its own session (process group) on POSIX, a job object on Windows (the child is
    created suspended, put in the job, then resumed, so none of its descendants escape). On
    Windows a child that cannot be put in a job is terminated before it ever runs, and this
    raises OSError (the fetch counts it as a miss, the publisher as a failure)."""
    if os.name != "nt":
        kw["start_new_session"] = True
        return subprocess.Popen(argv, **kw)
    import ctypes

    kw["creationflags"] = kw.get("creationflags", 0) | subprocess.CREATE_NEW_PROCESS_GROUP | 0x4  # CREATE_SUSPENDED
    p = subprocess.Popen(argv, **kw)
    p.pion_job = None
    handle = ctypes.c_void_p(int(p._handle))
    job = None
    try:
        class _BasicLimits(ctypes.Structure):  # JOBOBJECT_BASIC_LIMIT_INFORMATION
            _fields_ = [
                ("PerProcessUserTimeLimit", ctypes.c_int64),
                ("PerJobUserTimeLimit", ctypes.c_int64),
                ("LimitFlags", ctypes.c_uint32),
                ("MinimumWorkingSetSize", ctypes.c_size_t),
                ("MaximumWorkingSetSize", ctypes.c_size_t),
                ("ActiveProcessLimit", ctypes.c_uint32),
                ("Affinity", ctypes.c_size_t),
                ("PriorityClass", ctypes.c_uint32),
                ("SchedulingClass", ctypes.c_uint32),
            ]

        class _IoCounters(ctypes.Structure):  # IO_COUNTERS
            _fields_ = [(f"c{i}", ctypes.c_uint64) for i in range(6)]

        class _ExtLimits(ctypes.Structure):  # JOBOBJECT_EXTENDED_LIMIT_INFORMATION
            _fields_ = [
                ("BasicLimitInformation", _BasicLimits),
                ("IoInfo", _IoCounters),
                ("ProcessMemoryLimit", ctypes.c_size_t),
                ("JobMemoryLimit", ctypes.c_size_t),
                ("PeakProcessMemoryUsed", ctypes.c_size_t),
                ("PeakJobMemoryUsed", ctypes.c_size_t),
            ]

        k32 = ctypes.WinDLL("kernel32", use_last_error=True)
        k32.CreateJobObjectW.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        k32.CreateJobObjectW.restype = ctypes.c_void_p
        k32.SetInformationJobObject.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
        k32.SetInformationJobObject.restype = ctypes.c_int
        k32.AssignProcessToJobObject.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        k32.AssignProcessToJobObject.restype = ctypes.c_int
        job = k32.CreateJobObjectW(None, None)
        ext = _ExtLimits()
        ext.BasicLimitInformation.LimitFlags = 0x2000  # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        assigned = (
            bool(job)
            and bool(k32.SetInformationJobObject(ctypes.c_void_p(job), 9, ctypes.byref(ext), ctypes.sizeof(ext)))
            and bool(k32.AssignProcessToJobObject(ctypes.c_void_p(job), handle))
        )
        err = ctypes.get_last_error()
    except (OSError, AttributeError) as e:
        assigned, err = False, e
    if not assigned:
        try:
            p.kill()  # still suspended: it never ran a single instruction
            p.wait(5)
        except (OSError, subprocess.SubprocessError):
            pass
        if job:
            try:
                ctypes.WinDLL("kernel32").CloseHandle(ctypes.c_void_p(job))
            except (OSError, AttributeError):
                pass
        raise OSError(f"cannot put {argv[0]} in a job object ({err}); not starting it")
    p.pion_job = job
    if ctypes.WinDLL("ntdll").NtResumeProcess(handle) != 0:
        kill_tree(p)
        release_job(p)
        raise OSError(f"cannot resume {argv[0]}")
    return p


def job_active_processes(job):
    """How many processes still run in the Windows job object `job` (None if unknown)."""
    import ctypes

    class Accounting(ctypes.Structure):  # JOBOBJECT_BASIC_ACCOUNTING_INFORMATION
        _fields_ = [("times", ctypes.c_int64 * 4), ("TotalPageFaultCount", ctypes.c_uint32),
                    ("TotalProcesses", ctypes.c_uint32), ("ActiveProcesses", ctypes.c_uint32),
                    ("TotalTerminatedProcesses", ctypes.c_uint32)]

    info = Accounting()
    ok = ctypes.WinDLL("kernel32").QueryInformationJobObject(ctypes.c_void_p(job), 1, ctypes.byref(info), ctypes.sizeof(info), None)
    return info.ActiveProcesses if ok else None


def wait_gone(proc, deadline: float):
    """Wait (until `deadline`, time.monotonic()) for a killed `proc` and its tree to have really
    exited: on Windows TerminateJobObject only starts the termination, and the executable of a
    process that has not exited yet cannot be deleted (its staging directory would be left)."""
    if proc is None:
        return
    job = getattr(proc, "pion_job", None)
    if os.name == "nt" and job:
        while time.monotonic() < deadline:
            n = job_active_processes(job)
            if n is None or n == 0:
                break
            time.sleep(0.02)
    try:
        proc.wait(timeout=max(0.0, deadline - time.monotonic()))
    except (OSError, subprocess.SubprocessError):
        pass


def kill_tree(proc, wait_s: float = 5.0):
    """Kill `proc` and every process it started, whether or not `proc` itself still runs, then
    wait at most `wait_s` until they have really exited (wait_gone)."""
    if proc is None:
        return
    try:
        if os.name == "nt":
            job = getattr(proc, "pion_job", None)
            if job:
                import ctypes

                ctypes.WinDLL("kernel32").TerminateJobObject(ctypes.c_void_p(job), 1)
            elif proc.poll() is None:
                subprocess.run(["taskkill", "/T", "/F", "/PID", str(proc.pid)], capture_output=True, timeout=10)
        else:
            import signal

            os.killpg(proc.pid, signal.SIGKILL)  # the group outlives its leader
    except (OSError, subprocess.SubprocessError):
        pass
    try:
        proc.kill()
    except OSError:
        pass
    wait_gone(proc, time.monotonic() + wait_s)


class ChildGuard:
    """The child processes one process runs, for its watchdog. Starting a child and registering it
    happen under one lock, and `stop()` takes that lock first, so a deadline can never fall
    between the two: after `stop()` no child starts, and every child that did start is killed
    with its tree. Shared by the fetch and scripts/ci-toolchain.py."""

    def __init__(self):
        self.lock = threading.Lock()
        self.procs = []
        self.stopped = False

    def spawn(self, argv, **kw):
        """popen_group + registration, atomically; OSError once stopped. A watchdog marks the
        guard stopped without waiting for this lock (a process creation that hangs must not
        delay its report); a child whose creation finished after that is killed here at once."""
        with self.lock:
            if self.stopped:
                raise OSError(f"not starting {argv[0]}: the watchdog has stopped this process")
            p = popen_group(argv, **kw)
            if self.stopped:
                kill_tree(p, 0)
                raise OSError(f"{argv[0]} started as the watchdog stopped this process; killed")
            self.procs.append(p)
            return p

    def done(self, p):
        with self.lock:
            if p in self.procs:
                self.procs.remove(p)

    def stop(self, wait_s: float):
        """Refuse new children, kill every registered tree, wait (at most `wait_s` in all) until
        they have exited."""
        with self.lock:
            self.stopped = True
            procs = list(self.procs)
            for p in procs:
                kill_tree(p, 0)
            end = time.monotonic() + wait_s
            for p in procs:
                wait_gone(p, end)


def remove_tree(path: str, what: str) -> str:
    """Delete the directory `path`, never silently failing: read-only entries (zip members on
    Windows) are made writable and retried, and on Windows a few short retries cover a file whose
    last handle is still closing. Returns "" when `path` is gone, else the error (path, errno and
    winerror), which is also printed as a warning."""
    if not os.path.lexists(path):
        return ""

    def make_writable():
        # Read-only directories keep their entries from being deleted, read-only files (zip
        # members on Windows) cannot be deleted themselves: open everything up, then retry.
        for dp, dns, fns in os.walk(path):
            for n, mode in [(dp, stat.S_IRWXU)] + [(os.path.join(dp, d), stat.S_IRWXU) for d in dns] + \
                    [(os.path.join(dp, f), stat.S_IREAD | stat.S_IWRITE) for f in fns]:
                try:
                    if not os.path.islink(n):
                        os.chmod(n, mode)
                except OSError:
                    pass

    err = None
    for i in range(25 if os.name == "nt" else 3):
        try:
            shutil.rmtree(path)
            return ""
        except FileNotFoundError:
            pass
        except OSError as e:
            err = e
        if not os.path.lexists(path):
            return ""
        make_writable()
        if i:
            time.sleep(0.1)
    why = (f"cannot remove {what} {path}: {err.__class__.__name__} errno={getattr(err, 'errno', None)} "
           f"winerror={getattr(err, 'winerror', None)} on {getattr(err, 'filename', None)}: {getattr(err, 'strerror', err)}")
    print(f"::warning title=setup-pion: leftover directory::{why}", flush=True)
    return why


def release_job(proc):
    """Close the Windows job object handle `popen_group` made for `proc` (once it has ended or
    been killed with `kill_tree`); nothing on POSIX."""
    job = getattr(proc, "pion_job", None)
    if job:
        proc.pion_job = None
        try:
            import ctypes

            ctypes.WinDLL("kernel32").CloseHandle(ctypes.c_void_p(job))
        except (OSError, AttributeError):
            pass


class Watchdog:
    """Hard wall-clock limit that does not depend on the main thread returning from a blocked
    call (a trickling download, an unpack, a hung self-test). At the deadline a daemon thread:
    stops `guard` from starting children, reports at once (`on_expire`: the fetch writes its miss
    before anything that could block), then, within at most `grace_s`, kills the registered child
    trees, waits for them and removes the `cleanup` directories (a slow or stuck filesystem gets no
    more than that window), and exits with `exit_code` whatever is left. `claim()` lets the main
    thread finish instead (whoever claims first wins). Shared by the fetch and
    scripts/ci-toolchain.py."""

    def __init__(self, on_expire, exit_code: int, grace_s: float = 3.0):
        self.lock = threading.Lock()
        self.deadline = None
        self.done = False
        self.guard = ChildGuard()
        self.on_expire = on_expire
        self.exit_code = exit_code
        self.grace_s = grace_s
        self.stop = threading.Event()
        self.cleanup = {}  # directories to delete if the deadline ends the process (path -> what)
        threading.Thread(target=self._run, daemon=True).start()

    def arm(self, seconds):
        with self.lock:
            self.deadline = None if seconds is None else time.monotonic() + seconds

    def left(self):
        with self.lock:
            return None if self.deadline is None else self.deadline - time.monotonic()

    def claim(self) -> bool:
        with self.lock:
            if self.done:
                return False
            self.done = True
            self.stop.set()
            return True

    def _run(self):
        while not self.stop.wait(0.05):
            with self.lock:
                if self.done or self.deadline is None or time.monotonic() < self.deadline:
                    continue
                self.done = True
            end = time.monotonic() + self.grace_s
            # No child starts from now on. Set without the guard's lock: a spawn stuck in process
            # creation holds it, and the report must not wait for that (spawn re-checks the flag
            # after creating; guard.stop below takes the lock within the grace window).
            self.guard.stopped = True
            try:
                self.on_expire()
            except Exception:
                pass
            sys.stdout.flush()

            def wind_down():
                self.guard.stop(max(0.0, end - time.monotonic() - 0.5))
                for path, what in list(self.cleanup.items()):
                    remove_tree(path, what)

            t = threading.Thread(target=wind_down, daemon=True)
            t.start()
            t.join(max(0.0, end - time.monotonic()))
            sys.stdout.flush()
            os._exit(self.exit_code)


WATCHDOG = None  # the fetch's Watchdog (its guard starts and registers the children)
_LOOSE = ChildGuard()
FETCH_GRACE_S = 2.0  # after the fetch's deadline: stop children, remove staging, then exit regardless  # children started with no watchdog (in-process callers, tests)


def toolchain_platform() -> str:
    """`darwin-arm64`, `linux-x86_64`, `windows-arm64`, ... (scripts/package-release.sh spelling)."""
    osn = (env("RUNNER_OS") or platform.system()).lower()
    if osn.startswith(("mingw", "msys", "cygwin")):
        osn = "windows"
    osn = {"macos": "darwin", "win32": "windows"}.get(osn, osn)
    arch = (env("RUNNER_ARCH") or platform.machine()).lower()
    arch = {"x64": "x86_64", "amd64": "x86_64", "aarch64": "arm64"}.get(arch, arch)
    return f"{osn}-{arch}"


def normalize_rev(rev: str) -> str:
    rev = rev.strip()
    return rev.lower() if TOOLCHAIN_SHA_RE.fullmatch(rev.lower()) else rev


def toolchain_asset(rev: str, plat: str):
    """(release tag, asset name) of `rev`'s toolchain for `plat`; one name per (rev, plat)."""
    if not TOOLCHAIN_SHA_RE.fullmatch(rev):
        raise ToolchainMiss(f"pion-rev `{rev}` is not a full 40-hex commit SHA (fetch takes only commit SHAs: no tags or branches)")
    ext = ".zip" if plat.startswith("windows-") else ".tar.gz"
    return TOOLCHAIN_RELEASE_PREFIX + rev[0], f"pion-{rev}-{plat}{ext}"


# In a per-commit package (scripts/package-release.sh with PION_PACKAGE_COMMIT): the commit,
# platform and PION_VERSION it was built with.
TOOLCHAIN_MANIFEST = "pion-package.json"
TOOLCHAIN_MANIFEST_MAX = 4096


def toolchain_top_version(top: str, rev: str, plat: str) -> str:
    """The PION_VERSION (`X.Y.Z-g<first 12 hex of rev>`) in an archive's single top-level
    directory if it is the package `rev` names for `plat` as scripts/package-release.sh spells it
    (`pion-<PION_VERSION>-<os>-<arch>`, PION_VERSION from scripts/ci-toolchain.py), else ""."""
    m = re.fullmatch(rf"pion-(\d+\.\d+\.\d+-g{rev[:12]})-{re.escape(plat)}", top)
    return m.group(1) if m else ""


def toolchain_identity(top: str, rev: str, plat: str):
    """(problem, X.Y.Z): why the unpacked package in `top` is not `rev`'s for `plat` ("" if it
    is), and the compiler version it must report. The checksum only proves the bytes match their
    `.sha256`; this proves they are the package asked for: the directory name, and a
    TOOLCHAIN_MANIFEST (required, at most TOOLCHAIN_MANIFEST_MAX bytes) naming exactly `rev`,
    `plat` and the directory's version."""
    name = os.path.basename(top)
    version = toolchain_top_version(name, rev, plat)
    if not version:
        return f"it holds {name!r}, not the package of {rev} for {plat}", ""
    path = os.path.join(top, TOOLCHAIN_MANIFEST)
    if not os.path.isfile(path):
        return f"it has no {TOOLCHAIN_MANIFEST} naming {rev} and {plat}", ""
    try:
        with open(path, "rb") as f:
            raw = f.read(TOOLCHAIN_MANIFEST_MAX + 1)
        if len(raw) > TOOLCHAIN_MANIFEST_MAX:
            return f"its {TOOLCHAIN_MANIFEST} is over {TOOLCHAIN_MANIFEST_MAX} bytes", ""
        doc = json.loads(raw.decode("utf-8"))
    except (OSError, ValueError, UnicodeDecodeError) as e:
        return f"its {TOOLCHAIN_MANIFEST} is unreadable: {e}", ""
    if not isinstance(doc, dict):
        return f"its {TOOLCHAIN_MANIFEST} is not a JSON object", ""
    got = (doc.get("commit"), doc.get("platform"), doc.get("version"))
    if got != (rev, plat, version):
        return (f"its {TOOLCHAIN_MANIFEST} names commit {got[0]!r} / platform {got[1]!r} / version {got[2]!r}, "
                f"not {rev} / {plat} / {version}"), ""
    return "", version.split("-", 1)[0]


def toolchain_pair_problem(asset: str, sha_body: bytes, digest: str = None):
    """The one rule for a published (archive, `.sha256`) pair, shared by the fetch and by
    scripts/ci-toolchain.py before it reports a publish done: the `.sha256` is exactly one
    `<64 hex>  <asset>` line naming this archive, and (when `digest`, the archive's sha256, is
    given) its digest is the archive's. Returns ("", "") or (kind, reason) with kind `malformed`
    or `mismatch`."""
    if len(sha_body) > TOOLCHAIN_SHA_MAX:
        return "malformed", f"the .sha256 of {asset} is {len(sha_body)} bytes (> {TOOLCHAIN_SHA_MAX})"
    want = parse_sha_line(sha_body, asset)
    if not want:
        return "malformed", f"the .sha256 of {asset} is not one sha256 line naming {asset}"
    if digest is not None and digest.lower() != want:
        return "mismatch", f"{asset}: sha256 {digest.lower()} != published {want}"
    return "", ""


def toolchain_url(repo_url: str, rev: str, plat: str) -> str:
    tag, asset = toolchain_asset(rev, plat)
    return f"{repo_url.rstrip('/')}/releases/download/{tag}/{asset}"


LOOPBACK_HOSTS = ("127.0.0.1", "::1", "localhost")


def url_problem(url: str) -> str:
    """Why an anonymous download may not use `url`, or "": HTTPS only (an archive and its
    `.sha256` come from the same origin, so over plain HTTP the checksum proves nothing about
    where they came from); plain HTTP only to a loopback address (local mirrors and tests)."""
    import urllib.parse

    u = urllib.parse.urlparse(url)
    if u.scheme == "https" or (u.scheme == "http" and u.hostname in LOOPBACK_HOSTS):
        return ""
    return f"refusing {redact_url(url)}: downloads use HTTPS only (plain HTTP only to a loopback address)"


_ANON_REDIRECT = None


def _anon_redirect_cls():
    global _ANON_REDIRECT
    if _ANON_REDIRECT is None:
        import urllib.request

        class AnonRedirect(urllib.request.HTTPRedirectHandler):
            """Every redirect hop passes url_problem (no HTTPS -> HTTP downgrade), and a HEAD stays a HEAD
            (Python < 3.13 turns it into a GET, which downloads the whole archive)."""

            def redirect_request(self, req, fp, code, msg, headers, newurl):
                why = url_problem(newurl)
                if why:
                    raise ToolchainMiss(f"redirect from {redact_url(req.full_url)}: {why}", warn=True)
                new = super().redirect_request(req, fp, code, msg, headers, newurl)
                if new is not None and req.get_method() == "HEAD":
                    new.method = "HEAD"
                return new

        _ANON_REDIRECT = AnonRedirect
    return _ANON_REDIRECT


REDACTED_URL = "<unparsable URL>"


def redact_url(url) -> str:
    """`url` as it may appear in logs and annotations: scheme, host, port and path only. A redirect
    to an object store carries a temporary signature in its query string; it never goes to a log.
    Total: anything it cannot take apart (a bad port, an odd type) is REDACTED_URL."""
    import urllib.parse

    try:
        u = urllib.parse.urlsplit(str(url))
        host = u.hostname or ""
        port = u.port  # raises ValueError for a non-numeric or out-of-range port
        netloc = (f"[{host}]" if ":" in host else host) + (f":{port}" if port else "")
        return urllib.parse.urlunsplit((u.scheme, netloc, u.path, "", ""))
    except Exception:
        return REDACTED_URL


def redact_text(text) -> str:
    """`text` with every URL in it reduced by redact_url, and every query string left over
    (`?a=b...`, as in a bare request path an exception may quote) dropped. Total."""
    try:
        text = re.sub(r"[a-zA-Z][a-zA-Z0-9+.-]*://[^\s'\"<>]+", lambda m: redact_url(m.group(0)), str(text))
        return re.sub(r"\?[^\s'\"<>?]*=[^\s'\"<>]*", "?<redacted>", text)
    except Exception:
        return "<unprintable>"


def net_error_kind(e: BaseException) -> str:
    """A network exception as it may appear in logs: its type (and the type of the reason a
    URLError wraps), never its text, which can quote the request's URL or path."""
    import urllib.error

    reason = getattr(e, "reason", None) if isinstance(e, urllib.error.URLError) else None
    return e.__class__.__name__ + (f" ({reason.__class__.__name__})" if isinstance(reason, BaseException) else "")


def anon_open(req, timeout: float):
    """Open an anonymous request under the download URL policy (first URL and every redirect);
    raises ToolchainMiss for a refused URL, otherwise like urllib.request.urlopen. Shared with
    scripts/ci-toolchain.py's public reads."""
    import urllib.request

    why = url_problem(req.full_url)
    if why:
        raise ToolchainMiss(why, warn=True)
    return urllib.request.build_opener(_anon_redirect_cls()).open(req, timeout=timeout)


def _is_transient_http_status(code: int) -> bool:
    return code in (408, 429) or 500 <= code < 600


def _retry_delay_s(attempt: int, retry_delays) -> float:
    if not retry_delays:
        return 0.0
    d = retry_delays[attempt] if attempt < len(retry_delays) else retry_delays[-1]
    return max(0.0, float(d))


def _reset_sink(sink) -> bool:
    if sink is None:
        return True
    reset = getattr(sink, "reset", None)
    if callable(reset):
        reset()
        return True
    seek = getattr(sink, "seek", None)
    truncate = getattr(sink, "truncate", None)
    if callable(seek) and callable(truncate):
        try:
            seek(0)
            truncate(0)
            return True
        except OSError:
            return False
    return False


def http_head(url: str, timeout: float, max_attempts: int = 3, retry_delays=(0.25, 0.75)):
    """Anonymous HEAD `url` (redirects followed with HEAD) with bounded retries on transient
    failures before `timeout` elapses; raises like anon_open."""
    import http.client
    import urllib.error
    import urllib.request

    attempts = max(1, int(max_attempts))
    deadline = time.monotonic() + max(0.0, timeout)
    req = urllib.request.Request(url, method="HEAD", headers={"User-Agent": "setup-pion"})
    for attempt in range(attempts):
        remaining = deadline - time.monotonic()
        if remaining <= 0 and attempt > 0:
            raise TimeoutError(f"HEAD timeout reached before {redact_url(url)}")
        req_timeout = max(0.001, remaining) if timeout > 0 else timeout
        err = None
        try:
            with anon_open(req, req_timeout) as r:
                return r.status
        except urllib.error.HTTPError as e:
            if not _is_transient_http_status(e.code) or attempt + 1 >= attempts:
                raise
            e.close()
            err = e
        except (ToolchainMiss, ValueError):
            raise
        except (urllib.error.URLError, OSError, http.client.HTTPException) as e:
            if attempt + 1 >= attempts:
                raise
            err = e
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise err
        sleep_s = min(_retry_delay_s(attempt, retry_delays), remaining)
        if sleep_s > 0:
            time.sleep(sleep_s)
        if time.monotonic() >= deadline:
            raise err


def http_get(url: str, deadline: float, max_bytes: int, sink=None, accept: str = "application/octet-stream",
             read_timeout: float = 10.0, max_attempts: int = 3, retry_delays=(0.25, 0.75)):
    """Anonymous GET `url` (redirects followed) before `deadline` (time.monotonic()) with bounded
    retries on transient failures; returns (bytes or None, sha256 hex). Each connect or read waits
    at most `read_timeout` seconds (clamped to remaining deadline). The process Watchdog is the hard
    limit; this one turns the common slow cases into a clean miss reason."""
    import http.client
    import urllib.error
    import urllib.request

    shown = redact_url(url)  # what logs and reasons name (no query string, no fragment)
    attempts = max(1, int(max_attempts))
    req = urllib.request.Request(url, headers={"User-Agent": "setup-pion", "Accept": accept})
    for attempt in range(attempts):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ToolchainMiss(f"fetch timeout reached before {shown}", warn=True)
        h = hashlib.sha256()
        chunks = []
        total = 0
        err = None
        try:
            req_timeout = max(0.001, min(read_timeout, remaining))
            with anon_open(req, req_timeout) as r:
                declared = r.headers.get("Content-Length")
                if declared and declared.isdigit() and int(declared) > max_bytes:
                    raise ToolchainMiss(f"{shown} is {declared} bytes (> {max_bytes})", warn=True)
                while True:
                    if time.monotonic() > deadline:
                        raise ToolchainMiss(f"fetch timeout while downloading {shown} ({total} bytes so far)", warn=True)
                    b = r.read1(1 << 16) if hasattr(r, "read1") else r.read(1 << 16)
                    if not b:
                        break
                    total += len(b)
                    if total > max_bytes:
                        raise ToolchainMiss(f"{shown} exceeds {max_bytes} bytes", warn=True)
                    h.update(b)
                    if sink is not None:
                        sink.write(b)
                    else:
                        chunks.append(b)
                if declared and declared.isdigit() and int(declared) != total:
                    err = ToolchainMiss(f"{shown}: connection closed after {total} of {declared} bytes", warn=True)
                else:
                    return (None if sink is not None else b"".join(chunks)), h.hexdigest()
        except urllib.error.HTTPError as e:
            code = e.code
            e.close()
            if code == 404:
                raise ToolchainMiss(f"not published: {shown} (HTTP 404)")
            err = ToolchainMiss(f"HTTP {code} for {shown}", warn=True)
            if not _is_transient_http_status(code):
                raise err
        except ToolchainMiss:
            raise
        except ValueError as e:
            raise ToolchainMiss(f"network error for {shown}: {net_error_kind(e)}", warn=True)
        except (urllib.error.URLError, OSError, http.client.HTTPException) as e:
            err = ToolchainMiss(f"network error for {shown}: {net_error_kind(e)}", warn=True)
        if attempt + 1 >= attempts:
            raise err
        if sink is not None and total > 0 and not _reset_sink(sink):
            raise err
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise err
        sleep_s = min(_retry_delay_s(attempt, retry_delays), remaining)
        if sleep_s > 0:
            time.sleep(sleep_s)
        if time.monotonic() >= deadline:
            raise err


def archive_parts(name: str):
    norm = name.replace("\\", "/")
    parts = [p for p in norm.split("/") if p not in ("", ".")]
    if norm.startswith("/") or re.match(r"^[A-Za-z]:", norm) or ".." in parts:
        raise ToolchainMiss(f"archive entry with an unsafe path: {name!r}", warn=True)
    for p in parts:
        if WIN_RESERVED_RE.fullmatch(p) or WIN_BAD_CHARS_RE.search(p) or p.endswith((".", " ")):
            raise ToolchainMiss(f"archive entry with a name Windows cannot hold: {name!r}", warn=True)
    return parts


def unpack_toolchain(archive: str, dest: str) -> str:
    """Unpack `archive` into the empty `dest` (regular files and directories only, unique
    case-insensitive paths, bounded entry count and bytes actually written); returns its one
    top-level directory. The archive is closed on every path (Windows keeps open files)."""
    if archive.endswith(".zip"):
        import zipfile

        n = zip_entry_count(archive)
        if n is None or n > TOOLCHAIN_MAX_MEMBERS:
            raise ToolchainMiss(f"archive has more than {TOOLCHAIN_MAX_MEMBERS} entries (or no readable directory)", warn=True)
        with zipfile.ZipFile(archive) as zf:
            entries = []
            for info in zf.infolist():
                mode = (info.external_attr >> 16) & 0xFFFF
                if stat.S_ISLNK(mode):
                    raise ToolchainMiss(f"archive entry is a symlink: {info.filename!r}", warn=True)
                entries.append((info.filename, info.is_dir(), mode & 0o777, lambda i=info: zf.open(i)))
            return unpack_entries(entries, dest)
    import tarfile

    with tarfile.open(archive, "r:gz") as tf:
        entries = []
        for m in tf:  # streamed: the entry limit applies while the index is read
            if not (m.isdir() or m.isreg()):
                raise ToolchainMiss(f"archive entry is not a file or directory: {m.name!r}", warn=True)
            entries.append((m.name, m.isdir(), m.mode & 0o777, lambda m=m: tf.extractfile(m)))
            if len(entries) > TOOLCHAIN_MAX_MEMBERS:
                raise ToolchainMiss(f"archive has more than {TOOLCHAIN_MAX_MEMBERS} entries", warn=True)
        return unpack_entries(entries, dest)


def zip_entry_count(path: str):
    """Entry count from the zip's end-of-central-directory record, read before zipfile indexes
    the archive (None when there is no plain record: zip64 or a broken file)."""
    with open(path, "rb") as f:
        f.seek(0, os.SEEK_END)
        size = f.tell()
        f.seek(max(0, size - 65557))
        tail = f.read()
    i = tail.rfind(b"PK\x05\x06")
    if i < 0 or len(tail) < i + 22:
        return None
    n = int.from_bytes(tail[i + 10:i + 12], "little")
    return None if n == 0xFFFF else n


def unpack_entries(raw, dest: str) -> str:
    if len(raw) > TOOLCHAIN_MAX_MEMBERS:
        raise ToolchainMiss(f"archive has more than {TOOLCHAIN_MAX_MEMBERS} entries", warn=True)
    entries, kinds, spelling = [], {}, {}
    for name, is_dir, mode, opener in raw:
        parts = archive_parts(name)
        # Every path prefix has one spelling (no `Sub/` beside `sub/`) and one kind.
        for k in range(1, len(parts) + 1):
            prefix = "/".join(parts[:k])
            low = prefix.lower()
            if spelling.setdefault(low, prefix) != prefix:
                raise ToolchainMiss(f"archive has case-colliding paths: {spelling[low]!r} and {prefix!r}", warn=True)
        key = "/".join(parts).lower()
        if key in kinds and not (kinds[key] and is_dir):
            raise ToolchainMiss(f"archive has a duplicate entry: {name!r}", warn=True)
        kinds[key] = is_dir
        entries.append((parts, is_dir, mode, opener))
    tops = {e[0][0] for e in entries if e[0]}
    if len(tops) != 1 or not next(iter(tops)).startswith("pion-"):
        raise ToolchainMiss(f"archive must hold exactly one top-level pion-* directory, found {sorted(tops)[:5]}", warn=True)
    written = 0
    for parts, is_dir, mode, opener in entries:
        if not parts:
            continue
        target = os.path.join(dest, *parts)
        if is_dir:
            os.makedirs(target, exist_ok=True)
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with opener() as src, open(target, "xb") as dst:
            while True:
                b = src.read(1 << 20)
                if not b:
                    break
                written += len(b)  # what is really written, not the size the header claims
                if written > TOOLCHAIN_MAX_UNPACKED:
                    raise ToolchainMiss("archive unpacks to more than 1 GiB", warn=True)
                dst.write(b)
        if mode & 0o111:
            os.chmod(target, 0o755)
    return os.path.join(dest, next(iter(tops)))


def toolchain_files(root: str, plat: str):
    """(pionc, qbe, libpionrt.a, libpionrt_simd.a) paths a package for `plat` has (scripts/package-release.sh layout)."""
    exe = ".exe" if plat.startswith("windows-") else ""
    return (os.path.join(root, "bin", "pionc" + exe), os.path.join(root, "bin", "qbe" + exe),
            os.path.join(root, "lib", "libpionrt.a"), os.path.join(root, "lib", "libpionrt_simd.a"))


def missing_files(root: str, plat: str):
    return [os.path.relpath(p, root).replace("\\", "/") for p in toolchain_files(root, plat) if not os.path.isfile(p)]


def selftest_env(work: str) -> dict:
    e = {k: v for k, v in os.environ.items() if not k.startswith("PION_") or k in SELFTEST_KEEP_ENV}
    e["PION_CACHE_DIR"] = os.path.join(work, "cas")
    e["PION_GIT_CACHE_DIR"] = os.path.join(work, "git")
    return e


def run_selftest_cmd(argv, cwd, e, deadline, guard=None):
    """Run one self-test command, started and registered atomically by `guard` (the caller's
    watchdog's ChildGuard; default: the fetch's)."""
    if guard is None:
        guard = WATCHDOG.guard if WATCHDOG is not None else _LOOSE
    label = " ".join(argv[1:])
    remaining = deadline - time.monotonic()
    if remaining <= 0.1:
        raise ToolchainMiss(f"self-test timed out before `{label}`", warn=True)
    try:
        p = guard.spawn(argv, cwd=cwd, env=e, stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL)
    except OSError as ex:
        raise ToolchainMiss(f"self-test `{label}` could not start: {ex}", warn=True)
    try:
        out, err = p.communicate(timeout=remaining)
    except subprocess.TimeoutExpired:
        kill_tree(p)
        try:
            p.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            pass
        raise ToolchainMiss(f"self-test `{label}` timed out", warn=True)
    finally:
        guard.done(p)
        release_job(p)
    out = out.decode("utf-8", "replace")
    if p.returncode != 0:
        tail = (out + err.decode("utf-8", "replace")).strip().replace("\r", "")[-600:]
        raise ToolchainMiss(f"self-test `{label}` exited {p.returncode}: {tail}", warn=True)
    return out


def parse_version(out: str) -> dict:
    """The object `pionc --version --json` printed (its last JSON line) if it has a string
    `version`, else {}."""
    for line in reversed([ln for ln in out.splitlines() if ln.strip()]):
        try:
            doc = json.loads(line)
        except ValueError:
            continue
        if isinstance(doc, dict) and isinstance(doc.get("version"), str):
            return doc
        break
    return {}


def selftest_toolchain(root: str, plat: str, version: str, mode: str, timeout_s: float, guard=None):
    """Zero-environment check of the toolchain in `root`: its files are there, `--version --json`
    reports `version` (the package's X.Y.Z) and the target of `plat` (TOOLCHAIN_TARGETS), and
    (mode `run`) a fresh `pionc init` hello builds and runs. Returns ("", "") or (kind, why):
    kind `wrong` (the compiler is not the package's version or platform) or `selftest`."""
    gone = missing_files(root, plat)
    if gone:
        return "selftest", f"missing {', '.join(gone)}"
    pionc = os.path.abspath(toolchain_files(root, plat)[0])
    deadline = time.monotonic() + timeout_s
    work = tempfile.mkdtemp(prefix="pion-selftest-")
    try:
        e = selftest_env(work)
        doc = parse_version(run_selftest_cmd([pionc, "--version", "--json"], work, e, deadline, guard))
        ver = doc.get("version", "")
        if not ver:
            return "selftest", "`pionc --version --json` reported no version"
        if doc.get("target") != TOOLCHAIN_TARGETS[plat]:
            return "wrong", f"pionc reports target {doc.get('target')!r}, not {TOOLCHAIN_TARGETS[plat]!r} of {plat}"
        if ver != version:
            return "wrong", f"pionc reports version {ver!r}, not the package's {version}"
        if mode == "run":
            run_selftest_cmd([pionc, "init", "hello"], work, e, deadline, guard)
            run_selftest_cmd([pionc, "run"], os.path.join(work, "hello"), e, deadline, guard)
        return "", ""
    except ToolchainMiss as ex:
        return "selftest", ex.reason
    finally:
        remove_tree(work, "self-test directory")


def toolchain_package_check(archive: str, rev: str, plat: str, mode: str, selftest_s: float, work: str, deadline: float = None,
                            guard=None):
    """The one acceptance rule for a per-commit package file, shared by the fetch and by
    scripts/ci-toolchain.py, in two tiers the caller picks with `mode`:
      * `static` executes nothing: at most TOOLCHAIN_MAX_ARCHIVE bytes, unpacks into the empty
        `work` under unpack_toolchain's limits, passes toolchain_identity (directory name and
        pion-package.json commit / platform / version);
      * `version` / `run` add selftest_toolchain, which RUNS the package's compiler: it must
        report the package's version and `plat`'s target (TOOLCHAIN_TARGETS); `run` also builds
        and runs a hello. Only for a package the caller is about to use (the fetch) or built
        itself (the publisher before uploading), never for bytes a publisher merely read back.
    `guard` (a ChildGuard; default: the fetch's watchdog's) starts and registers every child the
    executing tier runs.
    Returns (kind, why, top): kind "" (accepted; `top` is the unpacked package), `unpack`,
    `wrong`, `selftest` or `timeout`."""
    if mode not in ("static", "version", "run"):
        raise ValueError(f"toolchain_package_check: unknown mode {mode!r}")
    import tarfile
    import zipfile

    size = os.path.getsize(archive)
    if size > TOOLCHAIN_MAX_ARCHIVE:
        return "unpack", f"{os.path.basename(archive)} is {size} bytes (> {TOOLCHAIN_MAX_ARCHIVE})", ""
    try:
        top = unpack_toolchain(archive, work)
    except ToolchainMiss as e:
        return "unpack", e.reason, ""
    except (OSError, tarfile.TarError, zipfile.BadZipFile, EOFError, ValueError) as e:
        return "unpack", f"cannot unpack {os.path.basename(archive)}: {e}", ""
    why, version = toolchain_identity(top, rev, plat)
    if why:
        return "wrong", why, top
    gone = missing_files(top, plat)  # static: both tiers require the package's files
    if gone:
        return "selftest", f"missing {', '.join(gone)}", top
    if mode == "static":
        return "", "", top
    if deadline is not None and time.monotonic() > deadline:
        return "timeout", f"fetch timeout after unpacking {os.path.basename(archive)}", top
    kind, why = selftest_toolchain(top, plat, version, mode, selftest_s, guard)
    return kind, why, top


# action.yml's default for `toolchain-sha256`: the input was not written. Anything else, an empty or
# blank value included (say an unset `${{ env.X }}`), is a value the caller meant to enforce.
TOOLCHAIN_SHA256_OMITTED = "(not given)"


def expected_toolchain_sha256(spec: str, plat: str):
    """(digest, problem) from the `toolchain-sha256` input: one 64-hex digest (this platform's), or
    lines `<platform> <sha256>` with `#` comments; problem is "" or why the value is unusable."""
    spec = spec.strip()
    if not spec:
        return "", "it is given but empty (an unset variable in the workflow?)"
    if re.fullmatch(r"[0-9a-fA-F]{64}", spec):
        return spec.lower(), ""
    found = {}
    for raw in spec.splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        m = re.fullmatch(r"(\S+)\s+([0-9a-fA-F]{64})", line)
        if not m or m.group(1) not in TOOLCHAIN_PLATFORMS:
            return "", f"`{line[:80]}` is not `<platform> <sha256>` (platforms: {', '.join(TOOLCHAIN_PLATFORMS)})"
        d = m.group(2).lower()
        if found.get(m.group(1), d) != d:
            return "", f"two different digests for {m.group(1)}"
        found[m.group(1)] = d
    if plat not in found:
        return "", f"no line for {plat}"
    return found[plat], ""


def fetch_toolchain(info: dict):
    """Fills `info` with outputs; raises ToolchainMiss. Installs only into a directory that does
    not exist or is empty: no reuse of anything already on disk (proving that a pile of files
    equals a published package is not worth the 1-4 s a download costs)."""
    rev = normalize_rev(inp("pion-rev"))
    plat = inp("platform") or toolchain_platform()
    info["platform"] = plat
    if not rev:
        raise ToolchainMiss("no pion-rev given")
    if plat not in TOOLCHAIN_PLATFORMS:
        raise ToolchainMiss(f"no prebuilt toolchain for platform `{plat}` (published: {', '.join(TOOLCHAIN_PLATFORMS)})")
    _, asset = toolchain_asset(rev, plat)
    url = toolchain_url(inp("repo-url") or TOOLCHAIN_REPO_URL, rev, plat)
    info["url"] = redact_url(url)
    mode = (inp("self-test") or "run").lower()
    if mode not in ("run", "version"):
        raise ToolchainMiss(f"self-test must be `run` or `version`, got `{mode}`", warn=True)
    timeout_s = inp("fetch-timeout-s", "20")
    selftest_s = inp("self-test-timeout-s", "40")
    if not (re.fullmatch(r"\d+", timeout_s) and re.fullmatch(r"\d+", selftest_s)):
        raise ToolchainMiss("fetch-timeout-s and self-test-timeout-s must be integers", warn=True)
    timeout_s, selftest_s = int(timeout_s), int(selftest_s)
    pinned = ""
    spec = env("PION_SETUP_IN_TOOLCHAIN_SHA256", TOOLCHAIN_SHA256_OMITTED)  # raw: a blank value is given, not omitted
    if spec != TOOLCHAIN_SHA256_OMITTED:
        pinned, why = expected_toolchain_sha256(spec, plat)
        if why:
            print(f"::warning title=setup-pion: toolchain-sha256 unusable::{why}. Not fetching; falling back to the source bootstrap.", flush=True)
            raise ToolchainMiss(f"toolchain-sha256: {why}")
    dest = inp("toolchain-dir")
    if dest:
        dest = os.path.abspath(os.path.expanduser(dest))
        if os.path.lexists(dest) and not (os.path.isdir(dest) and not os.path.islink(dest) and not os.listdir(dest)):
            raise ToolchainMiss(f"toolchain-dir {dest} must not exist or be empty (fetch never reuses or replaces anything)")
    else:
        base = env("RUNNER_TEMP") or os.path.join(os.path.expanduser("~"), ".cache")
        os.makedirs(base, exist_ok=True)
        dest = tempfile.mkdtemp(prefix=f"pion-toolchain-{rev[:12]}-{plat}-", dir=base)  # a fresh one every time
    info["toolchain-dir"] = dest
    if WATCHDOG is not None:
        # Hard limit over everything below, the final rename included: the miss is reported at
        # +3 s, and the process is gone by +5 s (FETCH_GRACE_S to stop children and clean up).
        WATCHDOG.arm(timeout_s + selftest_s + 5 - FETCH_GRACE_S)
    return download_toolchain(info, rev, plat, url, asset, dest, mode, timeout_s, selftest_s, pinned)


def download_toolchain(info, rev, plat, url, asset, dest, mode, timeout_s, selftest_s, pinned=""):
    deadline = time.monotonic() + timeout_s
    if pinned:
        # The caller's reviewed digest is the trust anchor: the release's `.sha256` (as
        # replaceable as the archive) is not read.
        sha_body, want = None, pinned
    else:
        sha_body, _ = http_get(url + ".sha256", deadline, TOOLCHAIN_SHA_MAX)
        kind, why = toolchain_pair_problem(asset, sha_body)
        if kind:
            raise ToolchainMiss(f"{why} ({redact_url(url)}.sha256)", warn=True)
        want = parse_sha_line(sha_body, asset)
    parent = os.path.dirname(dest)
    os.makedirs(parent, exist_ok=True)
    # Private staging next to `dest` (same filesystem): the candidate is downloaded, unpacked and
    # fully self-tested here, then moved into place with one rename.
    staging = tempfile.mkdtemp(prefix=".pion-fetch-", dir=parent)
    if WATCHDOG is not None:
        WATCHDOG.cleanup[staging] = "fetch staging directory"
    try:
        archive = os.path.join(staging, asset)
        with open(archive, "wb") as f:
            _, got = http_get(url, deadline, TOOLCHAIN_MAX_ARCHIVE, sink=f)
        if pinned:
            if got != pinned:
                shard_tag = TOOLCHAIN_RELEASE_PREFIX + rev[0]
                print(
                    f"::warning title=setup-pion: toolchain-sha256 mismatch::{asset} has sha256 {got}, not the reviewed "
                    f"{pinned} given in toolchain-sha256 ({redact_url(url)}). Not unpacking or running it; falling back to the source "
                    f"bootstrap. `toolchain-sha256` verifies the `{shard_tag}` archive (get it from "
                    f"`setup-pion-ci.py status --rev {rev}`), NOT the `vX.Y.Z` Release `SHA256SUMS`. "
                    "If the digest came from `status --rev`, the published asset is not the one reviewed with the pin "
                    "(or a re-publish after pruning made other bytes): check before updating the digest.",
                    flush=True,
                )
                raise ToolchainMiss(
                    f"toolchain-sha256 mismatch: {got} != {pinned} "
                    f"(toolchain-sha256 verifies the {shard_tag} archive, NOT the vX.Y.Z Release SHA256SUMS; "
                    f"get it from setup-pion-ci.py status --rev {rev})"
                )
            kind = ""
        else:
            kind, why = toolchain_pair_problem(asset, sha_body, got)
        if kind:
            print(
                f"::warning title=setup-pion: toolchain checksum mismatch::{why} "
                f"({redact_url(url)}). Not using it; falling back to the source bootstrap. If this repeats, the published asset "
                "or the network path is corrupt: report it to AFK-surf/pion.",
                flush=True,
            )
            raise ToolchainMiss(f"checksum mismatch: {got} != {want}")
        log(f"setup-pion: downloaded {asset} ({os.path.getsize(archive)} bytes, sha256 {got} verified)")
        kind, why, top = toolchain_package_check(archive, rev, plat, mode, selftest_s, os.path.join(staging, "x"), deadline)
        if kind == "wrong":
            print(f"::warning title=setup-pion: wrong toolchain package::{asset} is not the requested package: {why} ({redact_url(url)}). "
                  "Not using it; falling back to the source bootstrap.", flush=True)
            raise ToolchainMiss(f"wrong package: {why}")
        if kind == "selftest":
            raise ToolchainMiss(f"{asset} failed its self-test: {why}", warn=True)
        if kind:
            raise ToolchainMiss(why, warn=True)
        try:
            if os.path.isdir(dest):
                os.rmdir(dest)  # empty (checked above); fails if something appeared meanwhile
            os.rename(top, dest)
        except OSError as e:
            raise ToolchainMiss(f"cannot move the toolchain into {dest}: {e}", warn=True)
    finally:
        remove_tree(staging, "fetch staging directory")
        if WATCHDOG is not None:
            WATCHDOG.cleanup.pop(staging, None)
    info.update(pionc=toolchain_files(dest, plat)[0], source="download", sha256=want)
    return info


def parse_sha_line(body: bytes, asset: str) -> str:
    """The digest of a `<64 hex>  <asset>` line naming exactly `asset`, or ""."""
    m = re.fullmatch(r"([0-9a-fA-F]{64})[ \t]+\*?([^\r\n/\\]+)\r?\n?", body.decode("utf-8", "replace"))
    return m.group(1).lower() if m and m.group(2).strip() == asset else ""


def fetch_outputs(hit: bool, out: dict, reason: str):
    return [
        ("toolchain-hit", "true" if hit else "false"),
        ("pionc", out.get("pionc", "") if hit else ""),
        ("toolchain-dir", out.get("toolchain-dir", "") if hit else ""),
        ("toolchain-source", out.get("source", "") if hit else "none"),
        ("toolchain-platform", out.get("platform", "")),
        ("toolchain-url", out.get("url", "")),
        ("miss-reason", reason.replace("\n", " ").replace("\r", " ")),
    ]


def report_miss(out: dict, reason: str, warn_level: bool):
    level = "warning" if warn_level else "notice"
    print(f"::{level} title=setup-pion: no prebuilt toolchain::{reason}; the caller's source bootstrap takes over", flush=True)
    try:
        append_kv("GITHUB_OUTPUT", fetch_outputs(False, out, reason))
    except (OSError, SetupError) as e:
        print(f"::warning title=setup-pion::cannot write outputs: {e}", flush=True)


def cmd_fetch() -> int:
    """Fail-open: whatever goes wrong (a hung download or self-test included), report
    `toolchain-hit=false` and exit 0."""
    global WATCHDOG
    t0 = time.monotonic()
    out = {"platform": "", "url": "", "toolchain-dir": ""}
    WATCHDOG = Watchdog(
        lambda: report_miss(out, f"fetch exceeded its time budget after {time.monotonic() - t0:.0f}s (watchdog)", True), 0,
        grace_s=FETCH_GRACE_S,
    )
    WATCHDOG.arm(120)  # until fetch_toolchain sets the real budget from the inputs
    try:
        fetch_toolchain(out)
        hit, reason, warn_level = True, "", False
    except ToolchainMiss as e:
        hit, reason, warn_level = False, e.reason, e.warn
    except Exception as e:  # fail-open on anything unexpected too
        hit, reason, warn_level = False, f"internal error: {e.__class__.__name__}: {redact_text(str(e))}", True
    if not WATCHDOG.claim():
        time.sleep(60)  # the watchdog is reporting and exiting the process
    elapsed = time.monotonic() - t0
    if not hit and not inp("toolchain-dir") and out.get("toolchain-dir"):
        try:
            os.rmdir(out["toolchain-dir"])  # the fresh default directory, still empty
        except OSError:
            pass
    if not hit:
        log(f"setup-pion: toolchain miss after {elapsed:.1f}s: {reason}")
        report_miss(out, reason, warn_level)
        return 0
    log(f"setup-pion: toolchain hit ({out['source']}) {out['pionc']} in {elapsed:.1f}s")
    if truthy(inp("add-to-path", "true")):
        append_kv_path(os.path.dirname(out["pionc"]))
    try:
        append_kv("GITHUB_OUTPUT", fetch_outputs(True, out, ""))
    except (OSError, SetupError) as e:
        print(f"::warning title=setup-pion::cannot write outputs: {e}", flush=True)
    return 0


def cmd_status(argv) -> int:
    """Which platforms have a published toolchain for a rev, or (no --rev) which of the newest
    main commits have all of them. Anonymous, bounded by --timeout-s, never fails (exit 0)."""
    import argparse
    import concurrent.futures
    import http.client
    import urllib.error
    import urllib.parse

    ap = argparse.ArgumentParser(prog="setup-pion-ci.py status")
    ap.add_argument("--rev", default="")
    ap.add_argument("--limit", type=int, default=30, help="newest main commits to check without --rev")
    ap.add_argument("--branch", default="main")
    ap.add_argument("--repo-url", default=TOOLCHAIN_REPO_URL)
    ap.add_argument("--api-url", default="https://api.github.com")
    ap.add_argument("--timeout-s", type=int, default=30)
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)

    def give_up():
        print(json.dumps({"ok": False, "error": f"no answer within {a.timeout_s}s"}) if a.json
              else f"status: no answer within {a.timeout_s}s (unknown)", flush=True)

    wd = Watchdog(give_up, 0)
    wd.arm(a.timeout_s)
    deadline = time.monotonic() + a.timeout_s

    def published(rev, plat):
        """True: a well-formed `.sha256` naming the asset, and the archive itself answers
        (HEAD, nothing downloaded); False: either is 404 or the checksum file is malformed;
        None: unknown (network, timeout, other status)."""
        url = toolchain_url(a.repo_url, rev, plat)
        try:
            body, _ = http_get(url + ".sha256", deadline, TOOLCHAIN_SHA_MAX)
            if not parse_sha_line(body, url.rsplit("/", 1)[1]):
                return False
            http_head(url, max(1.0, min(10.0, deadline - time.monotonic())))
            return True
        except ToolchainMiss as e:
            return False if "HTTP 404" in e.reason else None
        except urllib.error.HTTPError as e:
            return False if e.code == 404 else None
        except (urllib.error.URLError, OSError, http.client.HTTPException, ValueError):
            return None

    owner_repo = "/".join(urllib.parse.urlparse(a.repo_url).path.strip("/").split("/")[:2])
    shard_memo = {}
    shard_lock = threading.Lock()

    def api_found(path):
        """True / False (HTTP 404) / None (unknown) for an anonymous API GET."""
        try:
            http_get(f"{a.api_url.rstrip('/')}/repos/{owner_repo}/{path}", deadline, 1 << 20, accept="application/vnd.github+json")
            return True
        except ToolchainMiss as e:
            return False if "HTTP 404" in e.reason else None

    def shard_problem(rev):
        """Why nothing at all is published for `rev`, when its shard release is the reason: the
        release was deleted while its tag remains (it must be re-created), or it never existed."""
        tag = TOOLCHAIN_RELEASE_PREFIX + rev[0]
        with shard_lock:
            if tag in shard_memo:
                return shard_memo[tag]
        why = ""
        if api_found(f"releases/tags/{tag}") is False:
            has_tag = api_found(f"git/ref/tags/{tag}")
            if has_tag is True:
                why = (f"release `{tag}` is missing but its tag still exists: re-create the release for that tag "
                       "(every package of this shard is unreachable until then)")
            elif has_tag is False:
                why = f"release `{tag}` does not exist (nothing has been published in this shard yet)"
        with shard_lock:
            shard_memo[tag] = why
        return why

    class _Sink:
        def write(self, b):
            pass

        def reset(self):
            pass

    def archive_digest(rev, plat):
        """(sha256 of the archive's bytes as downloaded now, problem): for `--rev`, the value a
        caller reviews and pins (toolchain-sha256); it must agree with the published `.sha256`."""
        url = toolchain_url(a.repo_url, rev, plat)
        try:
            body, _ = http_get(url + ".sha256", deadline, TOOLCHAIN_SHA_MAX)
            claimed = parse_sha_line(body, url.rsplit("/", 1)[1])
            _, got = http_get(url, deadline, TOOLCHAIN_MAX_ARCHIVE, sink=_Sink())
        except ToolchainMiss as e:
            return None, e.reason
        if got != claimed:
            return None, f"the archive hashes to {got}, its .sha256 says {claimed}"
        return got, ""

    def check(rev):
        with concurrent.futures.ThreadPoolExecutor(len(TOOLCHAIN_PLATFORMS)) as ex:
            res = dict(zip(TOOLCHAIN_PLATFORMS, ex.map(lambda p: published(rev, p), TOOLCHAIN_PLATFORMS)))
        # One platform known to be missing settles it; unknown only when none is known missing
        # and some could not be checked.
        complete = False if any(v is False for v in res.values()) else (True if all(v is True for v in res.values()) else None)
        row = {"rev": rev, "platforms": res, "complete": complete}
        if a.rev:
            have = [p for p in TOOLCHAIN_PLATFORMS if res[p] is True]
            with concurrent.futures.ThreadPoolExecutor(max(1, len(have))) as ex:
                dg = dict(zip(have, ex.map(lambda p: archive_digest(rev, p), have)))
            row["sha256"] = {p: (dg[p][0] if p in dg else None) for p in TOOLCHAIN_PLATFORMS}
            problems = {p: dg[p][1] for p in have if dg[p][1]}
            if problems:
                row["sha256_problems"] = problems
            # Whether every published archive has a digest that agrees with its .sha256 (what a
            # caller would pin); a known disagreement is never reported as a clean commit.
            row["sha256_verified"] = bool(have) and not problems
        # Single-commit diagnosis only: in the list mode an all-missing commit is common (docs-only
        # pushes, superseded runs) and each shard query costs anonymous API quota.
        if a.rev and all(v is False for v in res.values()):
            why = shard_problem(rev)
            if why:
                row["shard_problem"] = why
        return row

    try:
        if a.rev:
            rev = normalize_rev(a.rev)
            toolchain_asset(rev, TOOLCHAIN_PLATFORMS[0])
            rows = [check(rev)]
        else:
            body, _ = http_get(f"{a.api_url.rstrip('/')}/repos/{owner_repo}/commits?sha={urllib.parse.quote(a.branch)}"
                               f"&per_page={max(1, min(a.limit, 100))}", deadline, 4 << 20, accept="application/vnd.github+json")
            revs = [c["sha"] for c in json.loads(body) if isinstance(c, dict) and TOOLCHAIN_SHA_RE.fullmatch(c.get("sha", ""))]
            with concurrent.futures.ThreadPoolExecutor(4) as ex:
                rows = list(ex.map(check, revs))
        result = {"ok": True, "rows": rows, "complete": [r["rev"] for r in rows if r["complete"] is True]}
    except (ToolchainMiss, ValueError, KeyError, TypeError) as e:
        result = {"ok": False, "error": redact_text(getattr(e, "reason", str(e)))}
    if not wd.claim():
        time.sleep(60)
    if a.json:
        print(json.dumps(result, sort_keys=True))
    elif not result["ok"]:
        print(f"status: unknown ({result['error']})")
    else:
        for r in result["rows"]:
            marks = " ".join(f"{p}={'yes' if v else ('no' if v is False else '?')}" for p, v in r["platforms"].items())
            n = sum(1 for v in r["platforms"].values() if v)
            state = {True: "complete", None: "unknown "}.get(r["complete"], "none    " if n == 0 else "partial ")
            if "release `" in r.get("shard_problem", "") and "missing" in r["shard_problem"]:
                state = "no-release"
            if a.rev and r.get("sha256_problems"):
                state = f"{state.strip()}, {len(r['sha256_problems'])} digest problem(s)"
            print(f"{r['rev']}  {state}  {marks}" + (f"  ({r['shard_problem']})" if r.get("shard_problem") else ""))
            if a.rev and any(r.get("sha256", {}).values()):
                # Ready to paste next to the pin (setup-pion `toolchain-sha256`).
                print("toolchain-sha256: |")
                for p, d in r["sha256"].items():
                    if d:
                        print(f"  {p} {d}")
            for p, why in (r.get("sha256_problems", {}) if a.rev else {}).items():
                print(f"# {p}: no digest: {why}")
        if not a.rev:
            print(f"newest commit with all {len(TOOLCHAIN_PLATFORMS)} platforms: {result['complete'][0] if result['complete'] else 'none in range'}")
    return 0


def main(argv) -> int:
    # Preserve the runner's encoding even when a diagnostic contains unrepresentable input.
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            try:
                stream.reconfigure(errors="backslashreplace")
            except (OSError, ValueError):
                pass
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    cmd, rest = argv[0], argv[1:]
    if cmd == "unzip":
        return unzip_main(rest)
    if cmd == "fetch":
        return cmd_fetch()
    if cmd == "status":
        return cmd_status(rest)
    try:
        if cmd == "restore":
            return cmd_restore()
        if cmd == "record-hits":
            return cmd_record_hits()
        if cmd == "save":
            return cmd_save()
    except SetupError as e:
        print(f"::error title=setup-pion::{e}", flush=True)
        return 1
    print(f"setup-pion: unknown subcommand {cmd!r}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
