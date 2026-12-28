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
  python3 scripts/e2e-shards.py warn <log> [<test step seconds>]
      One macOS E2E job's log against the table: a warning and a job summary for
      suites over 1.5x their reference and 5 s above it, and for a test step over
      the budget. Always exits 0 (the macOS E2E jobs run it after their test step).
  python3 scripts/e2e-shards.py table <run-id>...
      Rewrites scripts/e2e-shard-times.tsv from the E2E jobs of the given CI
      runs (`gh` CLI), e.g. the last few `main` push runs.
"""
import hashlib, json, os, re, shutil, statistics, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TABLE = os.path.join(ROOT, "scripts", "e2e-shard-times.tsv")
# Predicted pool wall per shard (s). macOS ARM64: the heaviest shard's test step must
# stay <= 88 s, and the step spends ~3 s outside the run-e2e-parallel.sh pool, so the
# pool gets 85 s. The target behind 88 s: a slow runner alone fails fewer than 1 in 200
# runs (5 per mille) under the 3-minute cap. Model: job = `Set up job` + ~8-16 s around
# the step + f x the step, f = a job's step time / its shard's median, replayed over the
# macOS E2E jobs of 2026-11-26..12-10 (~6,000), 3 shards per run, with the `Set up job`
# times of 2026-12-10 from 18:00Z on (stalls of 11-46 s in 10 of 52 jobs; the 15 days'
# own setup times give 100 s). An estimate for that target, not a proven rate. Recompute
# it (same model) only when the shard count changes or a new count of job times shows a
# worse distribution; never raise it because a change went over (docs/ci-template.md).
# Linux x86_64 keeps the earlier 112 s pool budget. A macOS-list suite without a
# reference time fails the check (its time would be a guess under a hard budget).
MACOS_TEST_STEP_BUDGET = 88.0
MACOS_OUTSIDE_POOL = 3.0
BUDGETS = {"macos-arm64": MACOS_TEST_STEP_BUDGET - MACOS_OUTSIDE_POOL, "linux-x86_64": 112.0}
BUDGET = BUDGETS["linux-x86_64"]
MAX_SPREAD = 25.0
REBALANCE_SPREAD = 2.0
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
# 22.7 s vs ~4.4 s); std-os / std-term / std-thread are rough until a run with their loops on.
STRESS_EXTRA = {
    "macos-arm64": {
        "std-proc": {"proc/e2e/run_e2e.sh": 18.3, "scripts/verify-all.sh --group std_tests": 6.0},
        "std-os": {"os/e2e/run_e2e.sh": 4.0},
        "std-term": {"term/e2e/run_e2e.sh": 0.5},
        "std-thread": {"thread/e2e/run_e2e.sh": 6.0},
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
    env.pop("PION_SKIP_CORE_TEST", None)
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
        if job == "macos-arm64":
            # Every macOS-list line needs a row of its own (each group too): a
            # missing row fails `check` instead of borrowing a shared time.
            return None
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
    the shard of static rows by index. A PION_E2E_IDLE=1 line runs beside the
    pool from its start, so a shard only has to last as long as it."""
    per = [[] for _ in range(n)]
    idle = [0.0] * n
    for i, (c, nm, wt, k, static) in enumerate(rows):
        k = assign.get(i, k) if assign else k
        if k is not None and 0 <= k < n:
            if c.startswith("PION_E2E_IDLE=1 "):
                idle[k] = max(idle[k], wt)
            else:
                per[k].append(wt)
    return [max(pool_wall(x, j), w) for x, w in zip(per, idle)]


def ok_walls(walls, budget=BUDGET, max_spread=MAX_SPREAD):
    return max(walls) <= budget and max(walls) - min(walls) <= max_spread


def plan(rows, n, j, budget=BUDGET, max_spread=MAX_SPREAD):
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
        if ok_walls(walls, budget, max_spread):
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


def site_workflow_runs_layout():
    # The site job covers site-related pull requests separately from test-linux.sh.
    # Require its unconditional full step, not a comment or skip-layout command.
    workflow = os.path.join(ROOT, ".github", "workflows", "site.yml")
    if not os.path.isfile(workflow):
        return False
    with open(workflow) as f:
        text = "\n".join(re.sub(r"\s+#.*$", "", line.rstrip()) for line in f
                         if not line.lstrip().startswith("#")) + "\n"
    if "SITE_SKIP_LAYOUT" in text:
        return False
    for event in ("push", "pull_request"):
        block = re.search(r"^  %s:\n((?:    .*\n|\n)+)" % event, text, re.M)
        paths = block and re.search(r"^    paths:\n((?:      - .*\n)+)", block[1], re.M)
        if not paths or "      - 'site/**'" not in paths[1].splitlines():
            return False
    job = re.search(r"^  site-e2e:\n((?:    .*\n|\n)+)", text, re.M)
    if not job or re.search(r"^    (?:if|continue-on-error):", job[1], re.M):
        return False
    run = 'run: sh site/run_e2e.sh "$PWD/out-site-tc/bin/pionc"'
    for step in re.split(r"^      - ", job[1], flags=re.M)[1:]:
        # Normalize the first key (after "- ") to the indentation of its siblings.
        keys = [line[8:] for line in ("        " + step).splitlines() if re.match(r"^        \S", line)]
        if run in keys and not any(re.match(r"(?:if|continue-on-error):", key) for key in keys):
            return True
    return False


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
        notime = sorted({nm for c, nm, wt, k, st in rows if missing(nm)})
        no_time_fails = job == "macos-arm64" and bool(notime)
        ok = not unmarked and not out_of_range and ok_walls(walls, BUDGETS[job]) and not over and not no_time_fails
        bad |= not ok
        print("[%s] %s E2E shards (%s, -j %d): predicted pool wall %s s (budget %.0f, spread %.0f, max %.0f)%s%s%s" % (
            "PASS" if ok else "FAIL", job, script, j, " / ".join("%.1f" % x for x in walls), BUDGETS[job], spread, MAX_SPREAD,
            "; %d static line(s) without `# shard K`" % len(unmarked) if unmarked else "",
            "; shard out of range: " + ", ".join(out_of_range) if out_of_range else "",
            ("; NO REFERENCE TIME (a macOS-list suite must have one): " if no_time_fails else "; no reference time (median used): ") + ", ".join(notime) if notime else ""))
        if job == "macos-arm64":
            print("  heaviest macOS test step predicted at %.1f s (budget %.0f s = pool %.0f s + %.0f s around it)" % (
                max(walls) + MACOS_OUTSIDE_POOL, MACOS_TEST_STEP_BUDGET, BUDGETS[job], MACOS_OUTSIDE_POOL))
        for pkg, w2 in stressed:
            print("  with the %s stress loops: predicted %s s (stress budget %.0f)" % (pkg, " / ".join("%.0f" % x for x in w2), STRESS_BUDGET))
        for pkg, k, wv in over:
            print("  FAIL: with the %s stress loops shard %d is predicted at %.0f s > %.0f s: move work off shard %d "
                  "or off that package's stressed suites" % (pkg, k, wv, STRESS_BUDGET, k))
        pinned = [(nm, k, wt) for c, nm, wt, k, st in rows if not st and mark_of(c) is not None]
        if pinned:
            print("  generated lines (explicit # shard K): " + ", ".join("%s -> %d (%.1fs)" % h for h in pinned))
        hashed = [(nm, k, wt) for c, nm, wt, k, st in rows if not st and mark_of(c) is None]
        if hashed:
            print("  generated lines (shard = hash of the name): " + ", ".join("%s -> %d (%.1fs)" % h for h in hashed))
        if not ok:
            moves = plan(rows, n, j, BUDGETS[job])
            after = predict(rows, n, j, moves)
            print("  `python3 scripts/e2e-shards.py rebalance` would change %d line(s) -> predicted %s s%s:" % (
                len(moves), " / ".join("%.0f" % x for x in after), "" if ok_walls(after, BUDGETS[job]) else " (STILL OVER: refresh the times or speed up the slowest suites)"))
            for i, s in sorted(moves.items()):
                print("    %s (%.1fs): shard %s -> %d" % (rows[i][1], rows[i][2], rows[i][3], s))
    # Check both sides of each split, including the actual no-flags list.
    mac = [strip_mark(c) for c in ci_list("verify-all", {})]
    off = ci_list("verify-all", {"MODE": "e2e-offloaded"})
    local = [strip_mark(c) for c in ci_list("verify-all", {"MODE": "full"})]
    linux = [{name_of(c) for c in ci_list("test-linux", env)}
             for env in ({"PION_SKIP_WASM_PLUGIN_JS_E2E": "1"}, {})]
    site = 'sh "$ROOT_DIR/site/run_e2e.sh" "$PIONC2"'
    site_part = "SITE_SKIP_LAYOUT=1 " + site
    j1 = 'PION_SHARD=2/6 sh "$ROOT_DIR/tests/e2e/wave_j1_soundness/run_e2e.sh" "$PIONC2"'
    splits = {j1: "PION_J1_RC_ONLY=1 " + j1}
    for cmd in mac:
        m = re.match(r'sh "\$ROOT_DIR/tests/e2e/(?:(p(?:29a|114|116|118|119|120|130|145))_|(diag_deps)/)', cmd)
        if m:
            splits["PION_%s_ALL=1 %s" % ((m[1] or m[2]).upper(), cmd)] = cmd
    # The backstop also defines a required merge command. Otherwise removing
    # just the merge side would silently turn a split into a full offload.
    for cmd in off:
        m = re.fullmatch(r"PION_(P[0-9]+[A-Z]?|DIAG_DEPS)_ALL=1 (.+)", cmd)
        if m:
            splits[cmd] = m[2]
    off_names = [name_of(c) for c in off]
    mac_names = [name_of(c) for c in mac]
    local_names = [name_of(c) for c in local]
    broken = [name_of(full) for full, part in splits.items()
              if off.count(full) != 1 or off_names.count(name_of(full)) != 1
              or mac.count(part) != 1 or mac_names.count(name_of(full)) != 1
              or local.count(full) != 1 or local_names.count(name_of(full)) != 1]
    site_name = name_of(site)
    if (mac.count(site_part) != 1 or mac_names.count(site_name) != 1
            or off_names.count(site_name) != 0
            or any("/site/run_e2e.sh" in c for c in off)
            or local.count(site) != 1 or local_names.count(site_name) != 1):
        broken.append(site_name)
    site_ok = site_workflow_runs_layout()
    lost = [name_of(c) for c in off if not all(name_of(c) in names for names in linux)]
    twice = [name_of(c) for c in off if name_of(c) in mac_names and c not in splits]
    ok = bool(site_ok) and not (lost or twice or broken)
    bad |= not ok
    print("[%s] %d macOS backstop commands: Linux lists and site workflow, split suites once in full mode%s%s%s%s" % (
        "PASS" if ok else "FAIL", len(off),
        "; not in both Linux lists: " + ", ".join(lost) if lost else "",
        "; still in the macOS list: " + ", ".join(twice) if twice else "",
        "; incomplete or duplicate split: " + ", ".join(broken) if broken else "",
        "" if site_ok else "; site.yml must run the complete site/run_e2e.sh"))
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
        moves = plan(rows, n, j, BUDGETS[job], REBALANCE_SPREAD)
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
                                 capture_output=True, text=True, check=True).stdout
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


# warn: one macOS E2E job's own log against the committed table (no API, no
# sampling): a `::warning` and a job summary naming the suites that took over
# 1.5x their reference and 5 s more in this run, and the test step when it took
# longer than the 88 s budget (same quantity: the whole test step, pool plus the
# ~3 s around it). One run only says that run was slow; CI governance counts the
# warnings across runs. Never fails and never changes the job's result; a job cut
# by the 3-minute cap may not reach it (the cap itself is counted from the job's
# conclusion).
WARN_FACTOR = 1.5
WARN_SLACK_S = 5.0


def warn(log_path, step_s):
    ref = load_table().get("macos-arm64", {})
    try:
        text = open(log_path, encoding="utf-8", errors="replace").read()
    except OSError as e:
        print("e2e-shards warn: no log (%s)" % e)
        return
    slow = []
    for m in re.finditer(r"\[PASS\] (.+?) \(([0-9.]+)s", text):
        nm, wall = strip_mark(m.group(1)), float(m.group(2))
        r = ref.get(nm)
        if r is not None and wall > WARN_FACTOR * r and wall > r + WARN_SLACK_S:
            slow.append((wall / r, nm, r, wall))
    slow.sort(reverse=True)
    over = step_s is not None and step_s > MACOS_TEST_STEP_BUDGET
    out = []
    if over:
        out.append("- this run's test step took **%.0f s** (from its start to its end: the shard's pool plus the ~%.0f s around it, the quantity the %.0f s budget of `scripts/e2e-shards.py check` predicts): this run was slower than the budget" % (step_s, MACOS_OUTSIDE_POOL, MACOS_TEST_STEP_BUDGET))
    if slow:
        out.append("- suites that took over %.1fx their reference and %.0f s more in this run (one run: a slow runner can do this; if the same names recur across runs, refresh their rows or make them cheaper):" % (WARN_FACTOR, WARN_SLACK_S))
        out += ["  - `%s`: %.1f s, reference %.1f s (%.2fx)" % (nm, w, r, x) for x, nm, r, w in slow]
    if not out:
        print("e2e-shards warn: test step %s s, no suite over its reference" % ("?" if step_s is None else "%.0f" % step_s))
        return
    print("::warning title=macOS E2E slower than its reference times in this run::" + "; ".join(
        (["test step %.0f s > %.0f s budget" % (step_s, MACOS_TEST_STEP_BUDGET)] if over else []) +
        ["%s %.1f s (reference %.1f s)" % (nm, w, r) for x, nm, r, w in slow]))
    text = "## macOS E2E against scripts/e2e-shard-times.tsv\n\n" + "\n".join(out) + "\n"
    print(text)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write(text)

if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "check":
        check()
    elif cmd == "rebalance" and sys.argv[2:] in ([], ["--sort"]):
        rebalance(sort=sys.argv[2:] == ["--sort"])
    elif cmd == "table" and len(sys.argv) > 2:
        table_from_runs(sys.argv[2:])
    elif cmd == "warn" and len(sys.argv) in (3, 4):
        warn(sys.argv[2], float(sys.argv[3]) if len(sys.argv) == 4 and sys.argv[3] else None)
    else:
        sys.exit(__doc__)
