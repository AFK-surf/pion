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
import time
import zipfile

KEY_FIELDS = ("cas_key", "cas_lock_prefix", "cas_restore_prefix", "git_key", "git_restore_prefix")
INFO_FIELDS = ("os_arch", "pion_id", "cc_abi", "locks_hash")
SAFE_TOKEN_RE = re.compile(r"[^A-Za-z0-9._-]+")
# Purely transient CAS entries. `ssa/` is a primary artefact bucket (wasm32 units hit on
# `ssa/<key>.ssa`), so it is never trimmed.
# Mirrors `pionc cache pack-ci` (SPEC.md): per-process state that no later job can reuse.
CAS_TRANSIENT_DIRS = ("pins", "ssa_tmp", "ws_stage", "priv_obj", "inflight")
CAS_TRANSIENT_GLOBS = (".pion_ld.*", ".pion_ws.*", ".reaping.*")
GIT_TRANSIENT_DIRS = ("repos-v2", "repos", "trash")
CAS_LRU_BUCKETS = ("sig", "ssa", "obj", "bin", "testbin", "testmeta", "usig", "rt", "benchbin")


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


def utc_day() -> str:
    day = env("PION_SETUP_UTC_DAY").strip()
    if day:
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", day):
            raise SetupError(f"PION_SETUP_UTC_DAY must be YYYY-MM-DD, got {day!r}")
        return day
    return time.strftime("%Y-%m-%d", time.gmtime())


def finish_keys(prefix: str, base: dict) -> dict:
    """CAS: one snapshot per lock state per UTC day (`<key>-<day>`), restored by the exact lock
    prefix first, then by the toolchain prefix. Git: one snapshot per lock state."""
    git_prefix = f"{prefix}-git-{base['os_arch']}-"
    out = dict(base)
    out["cas_lock_prefix"] = f"{base['key']}-"
    out["cas_key"] = f"{base['key']}-{utc_day()}"
    out["cas_restore_prefix"] = base["restore_prefix"]
    out["git_key"] = f"{git_prefix}{base['locks_hash']}"
    out["git_restore_prefix"] = git_prefix
    return out


def builtin_keys(pionc: str, slot: str, prefix: str, locks, cc: str):
    pion_id_in = inp("pion-id")
    if pion_id_in:
        pion_id = token(pion_id_in)[:40]
    else:
        if not pionc:
            raise SetupError("no `pionc` found (set `pionc:` or `pion-id:`) to derive the CAS cache key")
        lines = [f"pionc\t{sha256_file(pionc).hexdigest()}"]
        for label, path in (
            ("qbe", find_sibling(pionc, "PION_QBE", ("qbe", "qbe.exe"))),
            ("libpionrt.a", find_rt_lib(pionc)),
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
    restore_prefix = f"{prefix}-cas-{slot}-{oa}-{pion_id}-{abi}-"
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
    )


def pionc_keys(pionc: str, slot: str, prefix: str, locks, cc_in: str):
    """`pionc cache key --json` (SPEC.md): {"ok":true,...,"os_arch","locks_hash","key","restore_prefix"}."""
    if not pionc:
        return None
    argv = [pionc, "cache", "key", "--slot", slot, "--prefix", f"{prefix}-cas"]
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
    return finish_keys(prefix, {k: doc.get(k) for k in INFO_FIELDS + ("key", "restore_prefix")})


def default_dir(input_name: str, env_name: str, leaf: str) -> str:
    d = inp(input_name) or env(env_name)
    if not d:
        d = os.path.join(env("RUNNER_TEMP") or os.path.join(os.path.expanduser("~"), ".cache"), leaf)
    return os.path.abspath(os.path.expanduser(d))


def cmd_restore() -> int:
    if truthy(inp("win-unzip-shim", "false")):
        install_unzip_shim()
    slot = token(inp("slot") or env("GITHUB_JOB") or "ci")
    prefix = token(inp("prefix", "pion"))
    locks = resolve_locks(inp("locks", "**/pion.lock"))
    cc_in = inp("cc")
    pionc = find_pionc()
    keys = None
    # `pion-id:` and `cc: none` have no `pionc cache key` equivalent: keep them on the built-in keys.
    if not inp("pion-id") and cc_in.lower() != "none":
        keys = pionc_keys(pionc, slot, prefix, locks, cc_in)
    source = "pionc"
    if keys is None:
        cc = cc_in or env("CC") or "cc"
        keys = builtin_keys(pionc, slot, prefix, locks, "" if cc.lower() == "none" else cc)
        source = "builtin"
    cas_dir = default_dir("cas-dir", "PION_CACHE_DIR", "pion-cas")
    # Resolved independently of PION_CACHE_DIR: pionc falls back to $PION_CACHE_DIR/git only when
    # PION_GIT_CACHE_DIR is unset, so a later PION_CACHE_DIR override would orphan the restored git cache.
    git_dir = default_dir("git-dir", "PION_GIT_CACHE_DIR", "pion-git")
    if os.path.normcase(git_dir) == os.path.normcase(cas_dir):
        raise SetupError("cas-dir and git-dir must differ")
    os.makedirs(cas_dir, exist_ok=True)
    os.makedirs(git_dir, exist_ok=True)
    log(f"setup-pion: keys from {source}: " + json.dumps({k: keys.get(k) for k in KEY_FIELDS + INFO_FIELDS}))
    log(f"setup-pion: PION_CACHE_DIR={cas_dir} PION_GIT_CACHE_DIR={git_dir} locks={locks}")
    env_pairs = [
        ("PION_CACHE_DIR", cas_dir),
        ("PION_GIT_CACHE_DIR", git_dir),
        ("PION_SETUP_CAS_DIR", cas_dir),
        ("PION_SETUP_GIT_DIR", git_dir),
        ("PION_SETUP_CAS_KEY", keys["cas_key"]),
        ("PION_SETUP_GIT_KEY", keys["git_key"]),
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


def builtin_pack(cas_dir: str, git_dir: str, drop_ssa: bool, drop_testbin: bool, drop_bin: bool, max_mb: int):
    before = {"cas": tree_bytes(cas_dir), "git": tree_bytes(git_dir)}
    if os.path.isdir(cas_dir):
        for d in CAS_TRANSIENT_DIRS:
            rm_any(os.path.join(cas_dir, d))
        if drop_ssa:
            # Keep the small `.syms` sidecars (like `pionc cache pack-ci`):
            # `--profile` builds recompile every cached unit without them.
            ssa_dir = os.path.join(cas_dir, "ssa")
            if os.path.isdir(ssa_dir) and not os.path.islink(ssa_dir):
                for name in os.listdir(ssa_dir):
                    if not name.endswith(".syms"):
                        rm_any(os.path.join(ssa_dir, name))
            else:
                rm_any(ssa_dir)
        if drop_testbin:
            rm_any(os.path.join(cas_dir, "testbin"))
            rm_any(os.path.join(cas_dir, "testmeta"))
        if drop_bin:
            rm_any(os.path.join(cas_dir, "bin"))
        remove_transient_children(cas_dir)
        for bucket in CAS_LRU_BUCKETS:
            remove_transient_children(os.path.join(cas_dir, bucket))
        if os.path.isdir(os.path.join(cas_dir, "git")):
            pack_git_tree(os.path.join(cas_dir, "git"))
    if os.path.isdir(git_dir):
        pack_git_tree(git_dir)
    evicted = lru_evict(cas_dir, max_mb * 1024 * 1024) if max_mb > 0 and os.path.isdir(cas_dir) else 0
    after = {"cas": tree_bytes(cas_dir), "git": tree_bytes(git_dir)}
    return {"source": "builtin", "before_bytes": before, "after_bytes": after, "lru_evicted_files": evicted}


def pionc_pack(pionc, cas_dir, git_dir, locks, drop_ssa, drop_testbin, drop_bin, max_mb, used_since=None):
    pionc = which_or_file(pionc)
    if not pionc:
        return None
    argv = [pionc, "cache", "pack-ci", "--cache-dir", cas_dir, "--git-dir", git_dir]
    if locks:
        argv += ["--locks", ",".join(locks)]
    if drop_ssa:
        argv.append("--drop-ssa")
    if drop_testbin:
        argv.append("--drop-testbin")
    if drop_bin:
        argv.append("--drop-bin")
    if used_since is not None:
        argv += ["--used-since", str(used_since)]
    if max_mb > 0:
        argv += ["--max-mb", str(max_mb)]
    argv.append("--json")
    try:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError):
        return None
    if r.returncode != 0:
        warn(f"`pionc cache pack-ci` exited {r.returncode}; using the built-in pack")
        return None
    lines = [ln for ln in r.stdout.splitlines() if ln.strip()]
    try:
        doc = json.loads(lines[-1]) if lines else None
    except ValueError:
        doc = None
    if not isinstance(doc, dict) or doc.get("ok") is not True:
        warn("`pionc cache pack-ci --json` did not report ok; using the built-in pack")
        return None
    return {"source": "pionc", "report": doc}


def skip_empty_git(save_cas: bool, save_git: bool, git_dir: str, reason: str):
    if save_git and (not os.path.isdir(git_dir) or tree_bytes(git_dir) == 0):
        save_git = False
        log(f"setup-pion: git cache dir empty; skipping git cache save ({git_dir})")
        if not save_cas:
            reason = "exact CAS hit and git cache dir empty"
    return save_git, reason


def cmd_save() -> int:
    cas_key = env("PION_SETUP_CAS_KEY").strip()
    git_key = env("PION_SETUP_GIT_KEY").strip()
    cas_dir = env("PION_SETUP_CAS_DIR").strip()
    git_dir = env("PION_SETUP_GIT_DIR").strip()
    if not (cas_key and git_key and cas_dir and git_dir):
        raise SetupError(
            "no cache keys/dirs in the environment: run `setup-pion` with `mode: restore` earlier in this job"
        )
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
    save_cas = not reason and env("PION_SETUP_CAS_HIT") != "true"
    save_git = not reason and env("PION_SETUP_GIT_HIT") != "true"
    if not reason and not (save_cas or save_git):
        reason = "exact cache hit for both caches"
    # A repo with no git dependencies would otherwise upload an empty `PION_GIT_CACHE_DIR`
    # entry; checked before packing too, so a CAS hit with an empty git dir packs nothing.
    save_git, reason = skip_empty_git(save_cas, save_git, git_dir, reason)
    if save_cas or save_git:
        max_mb_s = inp("max-mb", "0")
        if not re.fullmatch(r"\d+", max_mb_s):
            raise SetupError(f"max-mb must be a non-negative integer, got {max_mb_s!r}")
        drop_ssa = truthy(inp("drop-ssa", "false"))
        drop_testbin = truthy(inp("drop-testbin", "false"))
        drop_bin = truthy(inp("drop-bin", "false"))
        locks = [p for p in env("PION_SETUP_LOCKS").split(",") if p]
        pionc = inp("pionc") or env("PION_SETUP_PIONC")
        used_since = None
        if truthy(inp("working-set", "false")):
            for name in ("PION_SETUP_RESTORE_EPOCH", "JOB_START_EPOCH"):
                v = env(name).strip()
                if re.fullmatch(r"\d+", v):
                    used_since = int(v)
                    break
            if used_since is None:
                warn("working-set: no PION_SETUP_RESTORE_EPOCH or JOB_START_EPOCH; keeping the whole CAS")
        report = pionc_pack(pionc, cas_dir, git_dir, locks, drop_ssa, drop_testbin, drop_bin, int(max_mb_s), used_since)
        if report is None:
            if used_since is not None:
                # Only `pionc cache pack-ci` knows which rows a run used (`index.tsv`);
                # file times would be a guess, so the fallback keeps the whole CAS.
                warn("working-set: `pionc cache pack-ci` unavailable; the built-in pack keeps the whole CAS")
            report = builtin_pack(cas_dir, git_dir, drop_ssa, drop_testbin, drop_bin, int(max_mb_s))
        log("setup-pion: pack " + json.dumps(report, sort_keys=True))
        # Again after packing, which drops transient git state (`repos-v2/`, ...).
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
            ("git-key", git_key),
            ("skip-reason", reason),
        ],
    )
    return 0


def main(argv) -> int:
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    cmd, rest = argv[0], argv[1:]
    if cmd == "unzip":
        return unzip_main(rest)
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
