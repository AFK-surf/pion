"""E2E shard balance of the CI E2E jobs (scripts/run-e2e-parallel.sh --shard).

Each command line of an E2E list ends in its shard: `... # shard K`. The lists
themselves are the only record (no separate table that could drift): adding a
suite is one line, and it moves no other suite. A line a script generates
(one per std package, `printf ... >> "$E2E_CMDS"`) carries no comment and goes
to a stable hash of its name (run-e2e-parallel.sh). Lists: scripts/verify-all.sh
(macOS ARM64 E2E, 3 shards) and scripts/test-linux.sh (Linux x86_64 E2E, 2
shards; Linux ARM64 runs that list whole, ignoring the comments).

Balance is by predicted wall time, not by sums: run-e2e-parallel.sh runs a
shard's commands in a pool of -j workers in list order, so a shard ends when
its last worker does. The prediction replays that pool with each suite's
reference wall seconds (scripts/e2e-shard-times.tsv: median `[PASS] <name>
(<s>s, ...)` of CI runs, which already include the CPU contention of a full
pool). Checked against CI: run 48604837390 (macOS, 3 shards) predicted
121 / 78 / 130 s for measured pool walls of 121.3 / 77.9 / 129.7 s.

  python3 scripts/e2e-shards.py check
      Fails when a static line has no `# shard K` (or K out of range), when a
      shard's predicted pool wall exceeds the job's budget, or when the slowest
      and the fastest shard differ by more than MAX_SPREAD seconds (CI policy
      step), or when one std package's stress loops (STRESS_EXTRA) would put a
      shard over STRESS_BUDGET, and then prints the moves `rebalance` would make. Lists the
      generated lines with their hashed shard and time. A suite without a
      reference time counts as the median one.
  python3 scripts/e2e-shards.py rebalance [--sort]
      Changes as few `# shard K` comments as it can (an unmarked line, then
      single moves off the slowest shard) until check passes; no other line
      changes, so refreshing the times does not reshuffle the lists. `--sort`
      also orders the static lines slowest first (each keeping the comment lines
      above it): better packing, a large diff. Generated lines stay on their hash.
  python3 scripts/e2e-shards.py table <run-id>...
      Rewrites scripts/e2e-shard-times.tsv from the E2E jobs of the given CI
      runs (`gh` CLI), e.g. the last few `main` push runs.
"""
import hashlib, json, os, re, shutil, statistics, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TABLE = os.path.join(ROOT, "scripts", "e2e-shard-times.tsv")
# Predicted pool wall per shard (s): the job adds ~14 s around the pool
# (checkout, artifact download/unpack, timing steps); the merge-queue target for
# the heaviest macOS E2E job is <= 130 s.
BUDGET = 112.0
MAX_SPREAD = 25.0
# With one package's stress loops on (STRESS_EXTRA; only that package's own changes),
# no shard may be predicted over this (job ~154 s, 85 % of the 3-minute cap).
STRESS_BUDGET = 140.0
# (job, list script, shards, run-e2e-parallel -j on that runner, CI environment of the job)
JOBS = [
    ("macos-arm64", "verify-all", 3, 3, {}),
    ("linux-x86_64", "test-linux", 2, 4, {"PION_SKIP_WASM_PLUGIN_JS_E2E": "1"}),
]  # (Linux ARM64 E2E runs its whole list in one job: nothing to balance.)
# Substrings of the CI job names (a job of a called workflow is named "<caller> / <job>").
JOB_NAMES = {"macos-arm64": "macOS ARM64 E2E", "linux-x86_64": "Linux x86_64 E2E", "linux-arm64": "Linux ARM64 E2E"}
HEAD = "cat >> \"$E2E_CMDS\" <<'E2E'"
# Extra wall seconds of the suites a stress loop lengthens (scripts/e2e-stress-env.sh;
# only when that std package changed): check fails when one of them would put a
# shard's predicted pool wall over STRESS_BUDGET.
# macOS ARM64 from PR runs with the loops on (std-proc: run 48494750147, proc/e2e
# 22.7 s vs ~4.4 s); std-os / std-term are rough until a run with their loops on.
STRESS_EXTRA = {
    "macos-arm64": {
        "std-proc": {"proc/e2e/run_e2e.sh": 18.3, "scripts/verify-all.sh --group std_tests": 6.0},
        "std-os": {"os/e2e/run_e2e.sh": 4.0},
        "std-term": {"term/e2e/run_e2e.sh": 0.5},
    },
}
SHARD_MARK = re.compile(r"\s+#\s*shard\s+([0-9]+)\s*$")


def name_of(cmd):
    # Same as run-e2e-parallel.sh.
    cmd = re.sub(r"\s+#\s*shard\s+[0-9]+\s*$", "", cmd)
    m = re.search(r"([A-Za-z0-9_.-]+/(?:e2e|tests)/[A-Za-z0-9_.-]+/run_[A-Za-z0-9_]+\.sh|[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/run_[A-Za-z0-9_]+\.sh|scripts/[A-Za-z0-9_.-]+\.sh)", cmd)
    base = m.group(1) if m else cmd[:80]
    gm = re.search(r"\.sh\"? --group ([A-Za-z0-9_]+)", cmd)
    if m and gm:
        base += " --group " + gm.group(1)
    sm = re.search(r"PION_SHARD=([0-9]+/[0-9]+)", cmd)
    return "%s [%s]" % (base, sm.group(1)) if sm else base


def strip_mark(cmd):
    return SHARD_MARK.sub("", cmd).rstrip()


def mark_of(cmd):
    m = SHARD_MARK.search(cmd)
    return int(m.group(1)) if m else None


def hash_shard(cmd, n):
    return int(hashlib.sha256(name_of(cmd).encode()).hexdigest(), 16) % n


def ci_list(script, env_extra):
    """The E2E commands `<script> --e2e-only` hands run-e2e-parallel.sh on CI
    (the CI runners have openssl, python3 and sqlite3)."""
    src = open(os.path.join(ROOT, "scripts", script + ".sh")).read().splitlines()
    a = next(i for i, l in enumerate(src) if l.startswith("E2E_CMDS="))
    b = next(i for i, l in enumerate(src) if l.startswith('if [ -n "$E2E_SHARD" ]; then'))
    body = "\n".join(src[a:b]).replace("[ -f /usr/include/sqlite3.h ]", "true")
    d = tempfile.mkdtemp()
    stub = os.path.join(d, "bin")
    os.makedirs(stub)
    for c in ("openssl", "sqlite3"):
        p = os.path.join(stub, c)
        open(p, "w").write("#!/bin/sh\nexit 0\n")
        os.chmod(p, 0o755)
    env = dict(os.environ, ROOT_DIR=ROOT, RT_LOG_DIR=d, TMP_DIR=d, OUT_DIR=d, MODE="e2e",
               MULTIARCH_LIB_DIR="/nonexistent", PATH=stub + os.pathsep + os.environ["PATH"])
    env.pop("PION_SKIP_WASM_PLUGIN_JS_E2E", None)
    env.update(env_extra)
    try:
        # Only the E2E_CMDS file counts (what run-e2e-parallel.sh reads), never the
        # builder's stdout (e.g. the `e2e stress: ...` lines it prints).
        r = subprocess.run(["sh", "-c", body + '\nprintf "%s" "$E2E_CMDS" > "$RT_LOG_DIR/.cmds-path"'], env=env,
                           capture_output=True, text=True, cwd=ROOT)
        if r.returncode != 0:
            sys.exit("e2e-shards: building the %s list failed: %s" % (script, r.stderr[-500:]))
        cmds_path = open(os.path.join(d, ".cmds-path")).read()
        cmds = [l.strip() for l in open(cmds_path).read().splitlines()]
    finally:
        shutil.rmtree(d, ignore_errors=True)
    return [c for c in cmds if c and not c.startswith("#") and not c.startswith("NOTE:")]


def static_lines(script):
    """(source lines, the command lines of its `cat >> "$E2E_CMDS" <<'E2E'` heredocs)."""
    src = open(os.path.join(ROOT, "scripts", script + ".sh")).read().split("\n")
    out, i = [], 0
    while i < len(src):
        if src[i].startswith(HEAD):
            j = i + 1
            while src[j] != "E2E":
                if src[j].strip() and not src[j].strip().startswith("#"):
                    out.append(src[j].strip())
                j += 1
            i = j
        i += 1
    return src, out


def load_table():
    t = {}
    if os.path.exists(TABLE):
        for l in open(TABLE):
            if l.strip() and not l.startswith("#"):
                job, name, s = l.rstrip("\n").split("\t")
                t.setdefault(job, {})[name] = float(s)
    return t


def weight_fn(table, job):
    ref = table.get(job, {})
    dflt = statistics.median(ref.values()) if ref else 10.0

    def lookup(nm):
        if nm in ref:
            return ref[nm]
        # Logs from before `--group` names: one time for all groups of that script.
        g = nm.split(" --group ")[0] + " --group *"
        return ref.get(g)
    return lambda nm: lookup(nm) if lookup(nm) is not None else dflt, lambda nm: lookup(nm) is None


def pool_wall(walls, j):
    """Wall of a run-e2e-parallel.sh pool of j workers running `walls` in order."""
    free = [0.0] * j
    for w in walls:
        k = min(range(j), key=lambda x: free[x])
        free[k] += w
    return max(free) if walls else 0.0


def job_view(job, script, n, j, env, table):
    """[(cmd, name, weight, shard or None, static?)] of one job's CI list."""
    w, _ = weight_fn(table, job)
    _, st = static_lines(script)
    st_set = set(strip_mark(c) for c in st)
    rows = []
    for c in ci_list(script, env):
        k = mark_of(c)
        static = strip_mark(c) in st_set
        rows.append((c, name_of(c), w(name_of(c)), k if k is not None else (None if static else hash_shard(c, n)), static))
    return rows


def predict(rows, n, j, assign=None):
    """Predicted pool wall per shard, commands in list order; `assign` overrides
    the shard of static rows by index."""
    per = [[] for _ in range(n)]
    for i, (c, nm, wt, k, static) in enumerate(rows):
        k = assign.get(i, k) if assign else k
        if k is not None and 0 <= k < n:
            per[k].append(wt)
    return [pool_wall(x, j) for x in per]


def ok_walls(walls):
    return max(walls) <= BUDGET and max(walls) - min(walls) <= MAX_SPREAD


def plan(rows, n, j):
    """Fewest `# shard K` changes that make the job pass: unmarked or out-of-range
    static lines first go where the predicted wall grows least; then, while the
    slowest shard is over budget or the spread too wide, the single move of a
    static line that lowers the slowest predicted shard most. Returns
    {row index: new shard} for the lines whose comment changes."""
    assign = {}
    todo = [i for i, (c, nm, wt, k, static) in enumerate(rows) if static and (k is None or not 0 <= k < n)]
    for i in sorted(todo, key=lambda i: -rows[i][2]):
        assign[i] = min(range(n), key=lambda s: (predict(rows, n, j, {**assign, i: s})[s], s))
    for _ in range(len(rows)):
        walls = predict(rows, n, j, assign)
        if ok_walls(walls):
            break
        cur = (max(walls), max(walls) - min(walls))
        best = None
        hi = max(range(n), key=lambda s: walls[s])
        for i, (c, nm, wt, k, static) in enumerate(rows):
            if not static or assign.get(i, k) != hi:
                continue
            for s in range(n):
                if s == hi:
                    continue
                w2 = predict(rows, n, j, {**assign, i: s})
                score = (max(w2), max(w2) - min(w2))
                if score < cur and (best is None or score < best[0]):
                    best = (score, i, s)
        if best is None:
            break
        assign[best[1]] = best[2]
    return {i: s for i, s in assign.items() if rows[i][3] != s}


def check():
    table = load_table()
    bad = False
    for job, script, n, j, env in JOBS:
        rows = job_view(job, script, n, j, env, table)
        _, missing = weight_fn(table, job)
        unmarked = [nm for c, nm, wt, k, st in rows if st and k is None]
        out_of_range = [nm for c, nm, wt, k, st in rows if k is not None and not 0 <= k < n]
        walls = predict(rows, n, j)
        spread = max(walls) - min(walls)
        stressed = []
        combos = sorted(STRESS_EXTRA.get(job, {}).items())
        if len(combos) > 1:  # a change can touch several of these packages at once
            allx = {}
            for _, extra in combos:
                for nm, x in extra.items():
                    allx[nm] = allx.get(nm, 0.0) + x
            combos.append(("+".join(p for p, _ in combos), allx))
        for pkg, extra in combos:
            w2 = predict([(c, nm, wt + extra.get(nm, 0.0), k, st) for c, nm, wt, k, st in rows], n, j)
            stressed.append((pkg, w2))
        over = [(pkg, k, w2[k]) for pkg, w2 in stressed for k in range(n) if w2[k] > STRESS_BUDGET]
        ok = not unmarked and not out_of_range and ok_walls(walls) and not over
        bad |= not ok
        notime = sorted({nm for c, nm, wt, k, st in rows if missing(nm)})
        print("[%s] %s E2E shards (%s, -j %d): predicted pool wall %s s (budget %.0f, spread %.0f, max %.0f)%s%s%s" % (
            "PASS" if ok else "FAIL", job, script, j, " / ".join("%.0f" % x for x in walls), BUDGET, spread, MAX_SPREAD,
            "; %d static line(s) without `# shard K`" % len(unmarked) if unmarked else "",
            "; shard out of range: " + ", ".join(out_of_range) if out_of_range else "",
            "; no reference time (median used): " + ", ".join(notime) if notime else ""))
        for pkg, w2 in stressed:
            print("  with the %s stress loops: predicted %s s (stress budget %.0f)" % (pkg, " / ".join("%.0f" % x for x in w2), STRESS_BUDGET))
        for pkg, k, wv in over:
            print("  FAIL: with the %s stress loops shard %d is predicted at %.0f s > %.0f s: move work off shard %d "
                  "or off that package's stressed suites" % (pkg, k, wv, STRESS_BUDGET, k))
        hashed = [(nm, k, wt) for c, nm, wt, k, st in rows if not st]
        if hashed:
            print("  generated lines (shard = hash of the name): " + ", ".join("%s -> %d (%.1fs)" % h for h in hashed))
        if not ok:
            moves = plan(rows, n, j)
            after = predict(rows, n, j, moves)
            print("  `python3 scripts/e2e-shards.py rebalance` would change %d line(s) -> predicted %s s%s:" % (
                len(moves), " / ".join("%.0f" % x for x in after), "" if ok_walls(after) else " (STILL OVER: refresh the times or speed up the slowest suites)"))
            for i, s in sorted(moves.items()):
                print("    %s (%.1fs): shard %s -> %d" % (rows[i][1], rows[i][2], rows[i][3], s))
    if bad:
        print("FAIL: E2E shards: run `python3 scripts/e2e-shards.py rebalance` "
              "(and refresh the times with `python3 scripts/e2e-shards.py table <run-id>...` when they are stale)")
        sys.exit(1)


def rewrite_marks(script, changes):
    """Set `# shard K` on the static lines in `changes` ({stripped command: K}); no other line changes."""
    path = os.path.join(ROOT, "scripts", script + ".sh")
    src = open(path).read().split("\n")
    inside, done = False, set()
    for i, l in enumerate(src):
        if l.startswith(HEAD):
            inside = True
            continue
        if inside and l == "E2E":
            inside = False
            continue
        t = l.strip()
        if inside and t and not t.startswith("#") and strip_mark(t) in changes:
            indent = l[:len(l) - len(l.lstrip())]
            src[i] = "%s%s  # shard %d" % (indent, strip_mark(t), changes[strip_mark(t)])
            done.add(strip_mark(t))
    assert done == set(changes), "lines not found in %s: %s" % (script, set(changes) - done)
    open(path, "w").write("\n".join(src))


def sort_script(script, table):
    """Order the static lines slowest first (each keeping the comment lines above it)."""
    job = next(x[0] for x in JOBS if x[1] == script)
    w, _ = weight_fn(table, job)
    src, st = static_lines(script)
    new = sorted(st, key=lambda c: -w(name_of(c)))
    units, blocks, i = {}, [], 0
    while i < len(src):
        if src[i].startswith(HEAD):
            jj = i + 1
            while src[jj] != "E2E":
                jj += 1
            pend, ncmd, header = [], 0, []
            for l in src[i + 1:jj]:
                t = l.strip()
                if not t:
                    continue
                if t.startswith("#"):
                    if "e2e-shards.py" in t and ncmd == 0 and not pend:
                        header.append(l)
                    else:
                        pend.append(l)
                    continue
                units[t] = pend
                pend, ncmd = [], ncmd + 1
            blocks.append((i + 1, jj, header, ncmd, pend))
            i = jj
        i += 1
    out, last, it = [], 0, iter(new)
    for a, b, header, ncmd, trailing in blocks:
        out += src[last:a] + header
        for _ in range(ncmd):
            c = next(it)
            out += units[c] + [c]
        out += trailing
        last = b
    out += src[last:]
    open(os.path.join(ROOT, "scripts", script + ".sh"), "w").write("\n".join(out))


def rebalance(sort=False):
    table = load_table()
    for job, script, n, j, env in JOBS:
        if sort:
            sort_script(script, table)
        rows = job_view(job, script, n, j, env, table)
        moves = plan(rows, n, j)
        if moves:
            rewrite_marks(script, {strip_mark(rows[i][0]): s for i, s in moves.items()})
        print("%s: %d `# shard K` comment(s) changed%s" % (script, len(moves), ", lines sorted slowest first" if sort else ""))
    check()


def table_from_runs(run_ids):
    acc = {}
    for rid in run_ids:
        jobs = json.loads(subprocess.run(["gh", "api", "repos/AFK-surf/pion/actions/runs/%s/jobs?per_page=100" % rid, "-q", ".jobs"],
                                         capture_output=True, text=True, check=True).stdout)
        for jb in jobs:
            job = next((k for k, v in JOB_NAMES.items() if v in jb["name"]), None)
            if not job or jb.get("conclusion") != "success":
                continue
            log = subprocess.run(["gh", "api", "--allow-escape-sequences", "repos/AFK-surf/pion/actions/jobs/%s/logs" % jb["id"]],
                                 capture_output=True, text=True).stdout
            for l in log.splitlines():
                m = re.search(r"\[PASS\] (.+?) \(([0-9.]+)s", l)
                if m and ".sh" in m.group(1):
                    nm = strip_mark(m.group(1))
                    if nm in ("scripts/verify-all.sh", "scripts/test-linux.sh"):
                        nm += " --group *"  # a log from before `--group` names: one median time for all its groups
                    acc.setdefault(job, {}).setdefault(nm, []).append(float(m.group(2)))
    with open(TABLE, "w") as f:
        f.write("# Reference wall seconds per E2E suite and CI job: median [PASS] times of CI runs %s\n" % " ".join(run_ids))
        f.write("# (python3 scripts/e2e-shards.py table <run-id>...). Read by scripts/e2e-shards.py check / rebalance.\n")
        for job in sorted(acc):
            for nm in sorted(acc[job]):
                v = acc[job][nm]
                f.write("%s\t%s\t%.1f\n" % (job, nm, statistics.median(v)))


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "check":
        check()
    elif cmd == "rebalance" and sys.argv[2:] in ([], ["--sort"]):
        rebalance(sort=sys.argv[2:] == ["--sort"])
    elif cmd == "table" and len(sys.argv) > 2:
        table_from_runs(sys.argv[2:])
    else:
        sys.exit(__doc__)
