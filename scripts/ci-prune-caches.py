#!/usr/bin/env python3
"""Plan main cache retirement. A snapshot is an Actions cache response or a
list of paginated responses. Run from a clean main checkout. No PR checkout.
"""
import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from urllib.parse import urlencode

MAIN = "refs/heads/main"
REPO = "AFK-surf/pion"
READ_ONLY_EVENTS = frozenset(("pull_request", "pull_request_target", "merge_group"))
HEX = r"[0-9a-f]{64}"
ZIG = "cross-zig-0.17.1-linux-"
LANES = ("x64-e2e", "arm64-prep")
SITE = "pion-site-tc-v2-linux-x64-"
WASMI = "wasm-plugin-wasmi-linux-x64-"
WINDOWS = ("msys2-ucrt64-v2-gcc", "msys2-clangarm64-v2-clang")
QBE = "qbe-darwin-arm64-v1-"
QBE_PRODUCER = QBE + "${{ hashFiles('vendor/qbe/**', 'scripts/build-qbe.sh', 'scripts/build-qbe-san.sh', 'scripts/macos-version.sh') }}-"
QBE_KEY = re.compile(re.escape(QBE) + "(" + HEX + r")-[0-9a-f]{16}")
QBE_WIN_X64 = "qbe-windows-x86_64-v1-"
QBE_WIN_X64_PRODUCER = QBE_WIN_X64 + "${{ hashFiles('vendor/qbe/**', 'scripts/build-qbe.sh', 'scripts/win-arch.sh') }}-"
# Windows hashes other bytes in another order: its jobs take the prefixes `changes` hashed.
QBE_WIN_X64_OUTPUT = "${{ needs.changes.outputs.qbe_windows_x86_64_prefix }}"
QBE_WIN_X64_KEY = re.compile(re.escape(QBE_WIN_X64) + "(" + HEX + r")-[0-9a-f]{16}")
QBE_WIN_ARM64 = "qbe-windows-arm64-v1-"
QBE_WIN_ARM64_PRODUCER = QBE_WIN_ARM64 + "${{ hashFiles('vendor/qbe/**', 'scripts/build-qbe.sh', 'scripts/win-arch.sh') }}-"
QBE_WIN_ARM64_OUTPUT = "${{ needs.changes.outputs.qbe_windows_arm64_prefix }}"
QBE_WIN_ARM64_KEY = re.compile(re.escape(QBE_WIN_ARM64) + "(" + HEX + r")-[0-9a-f]{16}")
QBE_LINUX = "qbe-linux-x86_64-v1-"
QBE_LINUX_KEY = re.compile(re.escape(QBE_LINUX) + "(" + HEX + r")-[0-9a-f]{16}")
QBE_SAN = "qbe-san-linux-"
QBE_SAN_PRODUCERS = (
    QBE_SAN + "x86_64-v2-${{ hashFiles('vendor/qbe/**', 'scripts/build-qbe-san.sh') }}-",
    QBE_SAN + "arm64-v1-${{ hashFiles('vendor/qbe/**', 'scripts/build-qbe-san.sh') }}-",
)
QBE_SAN_KEY = re.compile(re.escape(QBE_SAN) + r"(x86_64-v2|arm64-v1)-(" + HEX + r")-[0-9a-f]{16}")
LEAN_TOOLCHAIN = "lean-toolchain-v2-"
LEAN_TOOLCHAIN_KEY = re.compile(
    re.escape(LEAN_TOOLCHAIN) + HEX
    + r"-([A-Za-z0-9]+-[A-Za-z0-9]+)-v[0-9.]+-[0-9a-f]{40}-(" + HEX + r")")
LEAN_BUILD = "lean-build-v1-"
LEAN_BUILD_KEY = re.compile(
    re.escape(LEAN_BUILD) + HEX + "-" + HEX
    + r"-([A-Za-z0-9]+-[A-Za-z0-9]+)-v[0-9.]+-[0-9a-f]{40}-(" + HEX + r")")
LEAN_CAS = "lean-pion-cas-v1-"
LEAN_CAS_KEY = re.compile(
    re.escape(LEAN_CAS) + r"([A-Za-z0-9]+-[A-Za-z0-9]+)-(" + HEX + r")-(" + HEX + r")")
LEAN_CAS_KEEP = 2
LEAN_CAS_GRACE = dt.timedelta(minutes=30)
PION_SEED = "pion-seed-v1-"
PION_SEED_KEY = re.compile(re.escape(PION_SEED) + r"([0-9a-f]{40})-([0-9a-f]{40})")
ORPHAN_PART_MAX_AGE = dt.timedelta(hours=168)
GENMC = "genmc-noble-x64-"
GENMC_KEY = re.compile(re.escape(GENMC) + r"llvm[0-9]+-o[0-9]+-([0-9a-f]{40})")
RETIRED = re.compile(
    r"msys2-pkgs-upd:(?:true|false)-conf:[0-9a-f]{8}-files:" + HEX
    + r"|msys2-(?:ucrt64|clangarm64)-v1-(?:gcc|clang)"
    + r"|cross-zig-0\.17\.1-linux-(?:(?:x64|arm64)-dist-v4|(?:x64|x64-e2e|arm64)-v3)"
    + r"|cross-zig-0\.17\.1-linux-x64-prep-v5-" + HEX + r"-(?:full|part)-[0-9a-f]{16}"
    + r"|pion-site-tc-linux-x64-" + HEX
    + r"|qbe-san-linux-x86_64-v1-" + HEX + r"-[0-9a-f]{16}"
    + r"|lean-proof-v[34]-" + HEX + "-" + HEX + r"-[A-Za-z0-9]+-[A-Za-z0-9]+-v[0-9.]+-[0-9a-f]{40}-" + HEX
    + r"|lean-toolchain-v1-" + HEX + r"-[A-Za-z0-9]+-[A-Za-z0-9]+-v[0-9.]+-[0-9a-f]{40}-" + HEX)
ROLLING = re.compile(re.escape(ZIG) + "(" + "|".join(LANES) + ")-v5-("
                     + HEX + r")-(?:(full|part)-)?[0-9a-f]{16}")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def git(*args):
    return subprocess.check_output(["git", *args], timeout=10)


def production_keys():
    # Use committed inputs only. Refuse new producer shapes until reviewed.
    ci = git("show", "HEAD:.github/workflows/ci.yml").decode()
    macos = git("show", "HEAD:.github/workflows/macos-lanes.yml").decode()
    site = git("show", "HEAD:.github/workflows/site.yml").decode()
    formal = git("show", "HEAD:.github/workflows/formal-proofs.yml").decode()
    block = ci.split("PION_CACHE_PREFIXES: |\n")
    require(len(block) == 2, "missing or duplicate producer list")
    lines = re.findall(r"^            (\S.*)$", block[1].split("          REPO:", 1)[0], re.M)
    win_end = len(LANES) + 1 + len(WINDOWS)
    require(len(lines) == win_end + 5
            and tuple(lines[len(LANES) + 1:win_end]) == WINDOWS
            and tuple(lines[win_end:]) == (QBE_PRODUCER, QBE_WIN_X64_PRODUCER, QBE_WIN_ARM64_PRODUCER) + QBE_SAN_PRODUCERS,
            "unexpected producers")
    qbe_save = re.search(
        r"uses: actions/cache/save@[0-9a-f]+\b(?:(?!\n      - ).)*?\n\s+with:.*?\n\s+key:\s*"
        + re.escape(QBE_PRODUCER + "${{ steps.qbe_key.outputs.h }}"),
        macos, re.S)
    require(qbe_save is not None, "unknown macOS QBE producer")
    for label, output in (("Windows x86_64", QBE_WIN_X64_OUTPUT), ("Windows ARM64", QBE_WIN_ARM64_OUTPUT)):
        qbe_win_save = re.search(
            r"uses: actions/cache/save@[0-9a-f]+\b(?:(?!\n      - ).)*?\n\s+with:.*?\n\s+key:\s*"
            + re.escape(output + "${{ steps.qbe_key.outputs.h }}"),
            ci, re.S)
        require(qbe_win_save is not None, f"unknown {label} QBE producer")
    for producer in QBE_SAN_PRODUCERS:
        require(re.search(r"uses: actions/cache/save@[0-9a-f]+\b(?:(?!\n      - ).)*?\n\s+with:.*?\n\s+key:\s*"
                          + re.escape(producer + "${{ steps.qbe_san_key.outputs.h }}"), ci, re.S) is not None,
                "unknown sanitized QBE producer")
    for action, prefix, label in (("restore", GENMC, "GenMC"), ("save", GENMC, "GenMC"),
                                  ("restore", LEAN_TOOLCHAIN, "Lean toolchain"),
                                  ("restore", LEAN_BUILD, "Lean build"),
                                  ("restore", LEAN_CAS, "Lean CAS")):
        require(re.search(
            r"uses: actions/cache/" + action + r"@[0-9a-f]+\b(?:(?!\n      - ).)*?\n\s+with:(?:(?!\n      - ).)*?\n\s+key:\s*"
            + re.escape(prefix), formal, re.S) is not None, f"unknown {label} producer")
    for label, text, var in (("ci.yml", ci, "seed_cache_prefix"),
                             ("macos-lanes.yml", macos, "prefix")):
        require(re.search(
            r"\b" + re.escape(var + "=" + PION_SEED + "${SEED_BLOB}-") + r'"',
            text) is not None,
            f"unknown bootstrap seed producer in {label}")
    require(re.findall(r'\bseed_cache_prefix=([^\s"]+)', ci) == [PION_SEED + "${SEED_BLOB}-"],
            "unexpected bootstrap seed prefix assignment in ci.yml")
    require(re.findall(r'\bprefix=(pion-seed-[^\s"]*)', macos) == [PION_SEED + "${SEED_BLOB}-"],
            "unexpected bootstrap seed prefix assignment in macos-lanes.yml")
    seed_saves = re.findall(
        r"uses: actions/cache/save@[0-9a-f]+\b(?:(?!\n      - ).)*?\n\s+with:(?:(?!\n      - ).)*?\n\s+key:\s*"
        r"\$\{\{ (?:steps\.decide|needs\.changes)\.outputs\.seed_cache_prefix \}\}\$\{\{ github\.sha \}\}\r?$",
        ci, re.S | re.M)
    require(len(seed_saves) == 2, "unknown bootstrap seed save steps")

    def expand(match):
        # hashFiles folds raw SHA-256 digests in the producer's input order.
        files = match[1].split("', '")
        digest = hashlib.sha256()
        for path in files:
            require(re.fullmatch(r"[a-zA-Z0-9_./-]+", path), "unsupported hash input")
            digest.update(hashlib.sha256(git("show", "HEAD:" + path)).digest())
        return digest.hexdigest()

    keys = [re.sub(r"\$\{\{ hashFiles\('([^()]+)'\) \}\}", expand, line) for line in lines[:win_end]]
    for lane, prefix in zip(LANES, keys):
        require(re.fullmatch(re.escape(ZIG + lane + "-v5-") + HEX + "-", prefix),
                "unknown Zig producer")
    require(re.fullmatch(WASMI + HEX, keys[len(LANES)]), "unknown wasmi producer")
    paths = re.findall(r"paths=\(\s*([\w./\s-]+)\)\s*"
                       r'digest=\$\(git ls-tree -r -z --full-tree HEAD -- "\$\{paths\[@\]\}" \| sha256sum\)', site)
    require(len(paths) == 1 and paths[0].split() and
            'key=' + SITE + '${digest%% *}' in site, "unknown site producer")
    tree = git("ls-tree", "-r", "-z", "--full-tree", "HEAD", "--", *paths[0].split())
    require(tree, "empty site inputs")
    return keys[:len(LANES)], keys[len(LANES):], SITE + hashlib.sha256(tree).hexdigest()


def timestamp(value):
    require(isinstance(value, str) and value.endswith("Z"), "expected UTC timestamp")
    return dt.datetime.fromisoformat(value[:-1] + "+00:00")


def pages(data, field):
    if isinstance(data, dict):
        # A file can also contain one already aggregated API response.
        rows = data[field]
        require(isinstance(rows, list), "invalid collection")
        data = [{"total_count": data["total_count"], field: rows[i:i + 100]}
                for i in range(0, max(len(rows), 1), 100)]
    require(isinstance(data, list) and data, "no pages")
    total = data[0]["total_count"]
    require(type(total) is int and total >= 0, "invalid count")
    result = {}
    for page in data:
        rows = page[field]
        require(type(page["total_count"]) is int and page["total_count"] == total
                and isinstance(rows, list) and len(rows) == min(100, total - len(result)),
                "truncated or inconsistent page")
        for row in rows:
            ident = row["id"]
            require(type(ident) is int and ident > 0 and ident not in result, "bad or duplicate ID")
            result[ident] = row
    require(len(result) == total and len(data) == max(1, (total + 99) // 100), "incomplete listing")
    return result


def uses_short_grace(lane):
    return lane.startswith(("lean-pion-cas-", "lean-build-")) or lane == "pion-seed"


def plan(rows, producers, cutoff, now=None):
    zig, fixed, site = producers
    required = set(fixed + zig)
    orphan_cutoff = (now - ORPHAN_PART_MAX_AGE) if now is not None else (cutoff - dt.timedelta(hours=96))
    keep, groups, priority = {}, {}, {}
    for ident, row in rows.items():
        key, ref, version = row["key"], row["ref"], row["version"]
        require(isinstance(key, str) and key and isinstance(ref, str) and ref
                and re.fullmatch(HEX, version), "bad cache identity")
        require(type(row["size_in_bytes"]) is int and row["size_in_bytes"] >= 0, "bad size")
        created = timestamp(row["created_at"])
        accessed = timestamp(row["last_accessed_at"])
        if ref != MAIN:
            keep[ident] = "other ref"
            continue
        if key in fixed:
            required.discard(key)
            keep[ident] = "current toolchain"
            continue
        match = ROLLING.fullmatch(key)
        if match:
            lane, generation, state = match.groups()
            prefix = ZIG + lane + "-v5-" + generation + "-"
            if prefix in zig:
                keep[ident] = "current Zig input"
                if state == "full":
                    required.discard(prefix)
        elif re.fullmatch(SITE + HEX, key):
            lane, generation, state = "site", key, "full"
            if key == site:
                keep[ident] = "current site"
        elif (qmatch := QBE_KEY.fullmatch(key)):
            # Glob hash order is not recomputed here; keep recent (<72h), latest fallback,
            # and the newest 2 complete generations per (lane, cache version).
            lane, generation, state = "qbe-darwin-arm64", qmatch[1], "full"
        elif (qwmatch := QBE_WIN_X64_KEY.fullmatch(key)):
            lane, generation, state = "qbe-windows-x86_64", qwmatch[1], "full"
        elif (qwamatch := QBE_WIN_ARM64_KEY.fullmatch(key)):
            lane, generation, state = "qbe-windows-arm64", qwamatch[1], "full"
        elif (qlmatch := QBE_LINUX_KEY.fullmatch(key)):
            lane, generation, state = "qbe-linux-x86_64", qlmatch[1], "full"
        elif (qsmatch := QBE_SAN_KEY.fullmatch(key)):
            lane, generation, state = QBE_SAN + qsmatch[1], qsmatch[2], "full"
        elif (ltmatch := LEAN_TOOLCHAIN_KEY.fullmatch(key)):
            lane, generation, state = "lean-toolchain-" + ltmatch[1], ltmatch[2], "full"
        elif (lbmatch := LEAN_BUILD_KEY.fullmatch(key)):
            lane, generation, state = "lean-build-" + lbmatch[1], lbmatch[2], "full"
        elif (lcmatch := LEAN_CAS_KEY.fullmatch(key)):
            lane, generation, state = "lean-pion-cas-" + lcmatch[1], lcmatch[2] + "-" + lcmatch[3], "full"
        elif (gmatch := GENMC_KEY.fullmatch(key)):
            lane, generation, state = "genmc-noble-x64", gmatch[1], "full"
        elif (psmatch := PION_SEED_KEY.fullmatch(key)):
            lane, generation, state = "pion-seed", psmatch[1] + "-" + psmatch[2], "full"
        elif RETIRED.fullmatch(key):
            priority[ident] = 0
        else:
            keep[ident] = "outside allowlist"
            continue
        # lean-pion-cas, lean-build, and pion-seed churn rapidly on main and restore
        # by exact key or prefix fallback; cap them to LEAN_CAS_KEEP newest entries
        # per (lane, version) while keeping a short grace window so concurrent PR
        # restores do not hit a cache deleted mid-run.
        # Retired keys (priority == 0) never enter the 72h recent hold.
        if ident not in priority and uses_short_grace(lane):
            if now is not None and max(created, accessed) >= now - LEAN_CAS_GRACE:
                keep.setdefault(ident, "recent")
        elif priority.get(ident) != 0 and max(created, accessed) >= cutoff:
            keep.setdefault(ident, "recent")
        if ident not in priority:
            priority[ident] = 1
            groups.setdefault((lane, version), []).append((created, ident, generation, state))

    require(not required, "missing current caches: " + ", ".join(sorted(required)))
    for (lane, _), entries in groups.items():
        entries.sort(reverse=True)
        keep.setdefault(entries[0][1], "latest fallback")
        complete = {}
        latest_full_created = None
        for created, ident, generation, state in entries:
            if state == "full":
                complete.setdefault(generation, ident)
                if latest_full_created is None or created > latest_full_created:
                    latest_full_created = created
        keep_n = LEAN_CAS_KEEP if uses_short_grace(lane) else 2
        for ident in list(complete.values())[:keep_n]:
            keep.setdefault(ident, "recent complete generation")
        # A partial fill for an input that never completed can still be resumed,
        # unless it is older than 168h and superseded by a newer complete generation.
        partial = set()
        for created, ident, generation, state in entries:
            if state == "part" and generation not in complete and generation not in partial:
                accessed = timestamp(rows[ident]["last_accessed_at"])
                superseded_and_stale = (
                    latest_full_created is not None
                    and latest_full_created > created
                    and max(created, accessed) < orphan_cutoff
                )
                if not superseded_and_stale:
                    keep.setdefault(ident, "incomplete fallback")
                partial.add(generation)
    candidates = sorted(priority.keys() - keep.keys(),
                        key=lambda i: (priority[i], timestamp(rows[i]["created_at"]), i))
    return candidates, keep


def api(path, delete=False):
    args = ["gh", "api", "--hostname", "github.com"]
    args += ["--method", "DELETE", "--silent"] if delete else ["--paginate", "--slurp"]
    raw = subprocess.check_output([*args, "repos/" + REPO + "/" + path], timeout=30)
    if not delete:
        return json.loads(raw)


def inventory():
    return pages(api("actions/caches?per_page=100&sort=created_at&direction=desc"), "actions_caches")


def list_runs(state):
    # The status index and count can briefly disagree during a transition.
    for attempt in range(2):
        if attempt:
            time.sleep(2)
        data = api("actions/runs?per_page=100&status=" + state)
        require(isinstance(data, list) and data, "invalid run listing")
        if len(data) > 1:
            continue
        total, rows = data[0]["total_count"], data[0]["workflow_runs"]
        require(type(total) is int and total >= 0 and isinstance(rows, list), "invalid run page")
        if total > 100 or total != len(rows):
            continue
        runs = pages(data, "workflow_runs")
        if all(run["status"] == state for run in runs.values()):
            return runs
    print("Deferred: inconsistent or oversized run listing", state)
    return None


def queued_time(value):
    require(isinstance(value, str) and
            re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?Z", value),
            "invalid queued run timestamp")
    return timestamp(value)


def idle(head, now=None):
    cutoff = (now or dt.datetime.now(dt.timezone.utc)) - dt.timedelta(hours=24)
    busy = False
    for state in ("queued", "in_progress"):
        runs = list_runs(state)
        if runs is None:
            return False
        for ident, run in runs.items():
            if state == "queued":
                created = queued_time(run.get("created_at"))
                updated = queued_time(run.get("updated_at"))
                if max(created, updated) < cutoff:
                    print("ignored stale queued run", ident)
                    continue
            event = run.get("event")
            if isinstance(event, str) and event in READ_ONLY_EVENTS:
                continue
            if str(ident) != os.getenv("GITHUB_RUN_ID"):
                busy = True
    if busy:
        print("Deferred: another run is active")
    return verify_head(head) and not busy


def verify_head(head):
    branch = api("git/ref/heads/main")
    require(isinstance(branch, list) and len(branch) == 1 and isinstance(branch[0], dict)
            and branch[0].get("ref") == MAIN and isinstance(branch[0].get("object"), dict),
            "invalid main ref")
    sha = branch[0]["object"].get("sha")
    require(isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}", sha), "invalid main SHA")
    if sha != head:
        print("Deferred: main moved")
        return False
    return True


def execute(args, head, producers, now):
    # Reserve time for the final listing within the job's three-minute limit.
    stop = int(os.getenv("JOB_START_EPOCH", time.time())) + 125
    cutoff = now - dt.timedelta(hours=args.min_age_hours)
    if args.snapshot_json:
        rows = pages(json.loads(args.snapshot_json.read_text()), "actions_caches")
    else:
        rows = inventory()
    candidates, keep = plan(rows, producers, cutoff, now=now)
    batch = candidates[:args.max_deletes]
    for ident, reason in keep.items():
        print("keep", ident, reason)
    for ident in candidates:
        print("candidate", ident, rows[ident]["size_in_bytes"], rows[ident]["key"])
    for name, ids in (("eligible", candidates), ("batch", batch)):
        print(name, len(ids), "bytes", sum(rows[i]["size_in_bytes"] for i in ids))
    if not args.apply or not batch:
        return
    if not idle(head, now):
        return
    # Re-plan the entire bounded batch before the first irreversible request.
    fresh = inventory()
    eligible, _ = plan(fresh, producers, cutoff, now=now)
    selected = [i for i in batch if i in eligible and fresh[i] == rows[i]]
    if not idle(head, now):
        return
    deleted = set()
    for index, ident in enumerate(selected):
        if time.time() >= stop:
            print("Deferred remaining IDs to leave time for verification")
            break
        if index and index % 5 == 0 and not idle(head, now):
            break
        # Later IDs may have been accessed while earlier DELETEs ran.
        query = urlencode(dict(ref=MAIN, key=rows[ident]["key"], per_page=100))
        current = pages(api("actions/caches?" + query), "actions_caches")
        if current.get(ident) != rows[ident]:
            print("skipped changed ID", ident)
            continue
        if not verify_head(head):
            break
        if time.time() >= stop:
            print("Deferred remaining IDs to leave time for verification")
            break
        api(f"actions/caches/{ident}", delete=True)
        deleted.add(ident)
        print("deleted", ident, flush=True)
    after = inventory()
    plan(after, producers, cutoff, now=now)
    require(not deleted.intersection(after), "deleted IDs still present")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true")
    mode.add_argument("--apply", action="store_true")
    parser.add_argument("--snapshot-json", type=Path)
    parser.add_argument("--min-age-hours", type=int, default=72)
    parser.add_argument("--max-deletes", type=int, default=40)
    args = parser.parse_args(argv)
    require(args.min_age_hours >= 72 and 1 <= args.max_deletes <= 100, "unsafe limits")
    head = git("rev-parse", "HEAD").decode().strip()
    if args.apply:
        require(not args.snapshot_json and os.getenv("GITHUB_REPOSITORY") == REPO
                and os.getenv("GITHUB_REF") == MAIN and os.getenv("GITHUB_SHA") == head
                and os.getenv("GITHUB_EVENT_NAME") in ("schedule", "workflow_dispatch"),
                "apply requires a live main maintenance run")
    now = dt.datetime.now(dt.timezone.utc)
    if not args.snapshot_json and not args.apply and not idle(head, now):
        print("Preview only: deletion would be deferred")
    execute(args, head, production_keys(), now)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, TypeError, KeyError, OSError, OverflowError, subprocess.SubprocessError) as exc:
        sys.exit(f"Cache maintenance stopped: {exc}")
