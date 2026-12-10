"""E2E shard balance of the CI E2E jobs (scripts/run-e2e-parallel.sh --shard).

run-e2e-parallel.sh assigns the commands of an E2E list to shards by index
(snake order), so the order of the lists in scripts/verify-all.sh (macOS
ARM64 E2E, 3 shards) and scripts/test-linux.sh (Linux x86_64 E2E, 2
shards; Linux ARM64 runs its list in one job) decides how many seconds
each shard runs. This script keeps that even, from reference times per suite in scripts/e2e-shard-times.tsv:

  python3 scripts/e2e-shards.py check
      Rebuilds each list as the CI job builds it, sums the reference seconds
      per shard and fails when the slowest and the fastest shard of a job
      differ by more than 40 s (CI policy step). A suite without a reference
      time counts as the median one.
  python3 scripts/e2e-shards.py rebalance
      Rewrites the order of the static lines of both lists (each line keeps
      the comment lines above it; dynamic lines stay where they are) so every
      shard gets about the same sum, slowest first within a shard. Only the
      order changes.
  python3 scripts/e2e-shards.py table <run-id>...
      Rewrites scripts/e2e-shard-times.tsv: the median `[PASS] <name> (<s>s)`
      time of each suite over the E2E jobs of the given CI runs (`gh` CLI),
      e.g. the last few `main` push runs:
      gh run list -R AFK-surf/pion -w ci -b main -e push -L 5 --json databaseId -q '.[].databaseId'
"""
import json, os, re, statistics, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TABLE = os.path.join(ROOT, "scripts", "e2e-shard-times.tsv")
MAX_SPREAD = 40.0
# (job, list script, shards, CI environment of the job)
JOBS = [
    ("macos-arm64", "verify-all", 3, {}),
    ("linux-x86_64", "test-linux", 2, {"PION_SKIP_WASM_PLUGIN_JS_E2E": "1"}),
]  # (Linux ARM64 E2E runs its whole list in one job: nothing to balance.)
JOB_NAMES = {"macos-arm64": "macOS ARM64 E2E", "linux-x86_64": "Linux x86_64 E2E", "linux-arm64": "Linux ARM64 E2E"}
HEAD = "cat >> \"$E2E_CMDS\" <<'E2E'"


def name_of(cmd):
    # Same as run-e2e-parallel.sh.
    m = re.search(r"([A-Za-z0-9_.-]+/(?:e2e|tests)/[A-Za-z0-9_.-]+/run_[A-Za-z0-9_]+\.sh|[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/run_[A-Za-z0-9_]+\.sh|scripts/[A-Za-z0-9_.-]+\.sh)", cmd)
    base = m.group(1) if m else cmd[:80]
    sm = re.search(r"PION_SHARD=([0-9]+/[0-9]+)", cmd)
    return "%s [%s]" % (base, sm.group(1)) if sm else base


def shard_of(idx, n):
    pos = idx % (2 * n)
    return pos if pos < n else 2 * n - 1 - pos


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
    r = subprocess.run(["sh", "-c", body + '\ncat "$E2E_CMDS"'], env=env, capture_output=True, text=True, cwd=ROOT)
    if r.returncode != 0:
        sys.exit("e2e-shards: building the %s list failed: %s" % (script, r.stderr[-500:]))
    cmds = [l.strip() for l in r.stdout.splitlines()]
    return [c for c in cmds if c and not c.startswith("#") and not c.startswith("NOTE:")]


def load_table():
    t = {}
    if os.path.exists(TABLE):
        for l in open(TABLE):
            if l.strip() and not l.startswith("#"):
                job, name, s = l.rstrip("\n").split("\t")
                t.setdefault(job, {})[name] = float(s)
    return t


def weights(table, job, names):
    ref = table.get(job, {})
    dflt = statistics.median(ref.values()) if ref else 10.0
    return [ref.get(nm, dflt) for nm in names], sorted({nm for nm in names if nm not in ref})


def sums(w, n):
    out = [0.0] * n
    for i, x in enumerate(w):
        out[shard_of(i, n)] += x
    return out


def check():
    table = load_table()
    bad = False
    for job, script, n, env in JOBS:
        names = [name_of(c) for c in ci_list(script, env)]
        w, missing = weights(table, job, names)
        s = sums(w, n)
        spread = max(s) - min(s)
        ok = spread <= MAX_SPREAD
        bad |= not ok
        print("[%s] %s E2E shards (%s): %s s of reference time, spread %.0f s (max %.0f)%s" % (
            "PASS" if ok else "FAIL", job, script, " / ".join("%.0f" % x for x in s), spread, MAX_SPREAD,
            "; no reference time: " + ", ".join(missing) if missing else ""))
    if bad:
        print("FAIL: E2E shards out of balance: run `python3 scripts/e2e-shards.py rebalance` "
              "(and refresh the times with `python3 scripts/e2e-shards.py table <run-id>...` when they are stale)")
        sys.exit(1)


def static_lines(script):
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


def rebalance_script(script, jobs, table):
    src, st = static_lines(script)
    lists = {job: ci_list(script, env) for job, s2, n, env in JOBS if s2 == script}
    n = next(n for job, s2, n, env in JOBS if s2 == script)
    pos, w, base, tot = {}, {}, {}, {}
    for job, cmds in lists.items():
        q, p = 0, []
        for idx, c in enumerate(cmds):
            if q < len(st) and c == st[q]:
                p.append(idx)
                q += 1
        assert q == len(st), "static lines of %s not found in its %s list" % (script, job)
        pos[job] = p
        names = [name_of(c) for c in cmds]
        ww, _ = weights(table, job, names)
        fixed = set(range(len(cmds))) - set(p)
        base[job] = [0.0] * n
        for i in fixed:
            base[job][shard_of(i, n)] += ww[i]
        w[job] = [ww[i] for i in p]
        tot[job] = sum(ww)
    k = len(st)
    js = list(lists)
    # slots[job][r]: the shard of the r-th static line in that job's list
    # (dynamic lines differ per job, e.g. the wasm_plugin line on ARM64).
    slots = {job: [shard_of(i, n) for i in pos[job]] for job in js}
    mean = {j: tot[j] / n for j in js}
    # Start: slowest first into the emptiest shard (first job's slots).
    sl = slots[js[0]]
    free = {s: [r for r in range(k) if sl[r] == s] for s in range(n)}
    load = list(base[js[0]])
    perm = [None] * k  # perm[r] = static line index placed at rank r
    for i in sorted(range(k), key=lambda i: -w[js[0]][i]):
        s = min((s for s in range(n) if free[s]), key=lambda s: load[s])
        perm[free[s].pop(0)] = i
        load[s] += w[js[0]][i]
    L = {j: list(base[j]) for j in js}
    for j in js:
        for r in range(k):
            L[j][slots[j][r]] += w[j][perm[r]]

    def score(Lj, j):
        return sum((x - mean[j]) ** 2 for x in Lj) / mean[j] ** 2

    improved = True
    while improved:
        improved = False
        for r1 in range(k):
            for r2 in range(r1 + 1, k):
                x, y = perm[r1], perm[r2]
                delta, newL = 0.0, {}
                for j in js:
                    s1, s2 = slots[j][r1], slots[j][r2]
                    if s1 == s2:
                        continue
                    Lj = list(L[j])
                    d = w[j][y] - w[j][x]
                    Lj[s1] += d
                    Lj[s2] -= d
                    delta += score(Lj, j) - score(L[j], j)
                    newL[j] = Lj
                if newL and delta < -1e-12:
                    perm[r1], perm[r2] = y, x
                    L.update(newL)
                    improved = True
    # Slowest first within each shard (of the first job's slots).
    for s in range(n):
        rs = [r for r in range(k) if sl[r] == s]
        items = sorted((perm[r] for r in rs), key=lambda i: -w[js[0]][i])
        for r, i in zip(rs, items):
            perm[r] = i
    new = [st[perm[r]] for r in range(k)]
    # Rewrite: each command with the comment lines directly above it.
    units, blocks, i = {}, [], 0
    while i < len(src):
        if src[i].startswith(HEAD):
            j = i + 1
            while src[j] != "E2E":
                j += 1
            pend, ncmd, header = [], 0, []
            for l in src[i + 1:j]:
                t = l.strip()
                if not t:
                    continue
                if t.startswith("#"):
                    if "snake sharding" in t and ncmd == 0 and not pend:
                        header.append(l)
                    else:
                        pend.append(l)
                    continue
                units[t] = pend
                pend, ncmd = [], ncmd + 1
            blocks.append((i + 1, j, header, ncmd, pend))
            i = j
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


def rebalance():
    table = load_table()
    for script in ("verify-all", "test-linux"):
        rebalance_script(script, None, table)
    check()


def table_from_runs(run_ids):
    acc = {}
    for rid in run_ids:
        jobs = json.loads(subprocess.run(["gh", "api", "repos/AFK-surf/pion/actions/runs/%s/jobs" % rid, "-q", ".jobs"],
                                         capture_output=True, text=True, check=True).stdout)
        for j in jobs:
            job = next((k for k, v in JOB_NAMES.items() if j["name"].startswith(v)), None)
            if not job or j.get("conclusion") != "success":
                continue
            log = subprocess.run(["gh", "run", "view", "-R", "AFK-surf/pion", "--job", str(j["id"]), "--log"],
                                 capture_output=True, text=True).stdout
            for l in log.splitlines():
                m = re.search(r"\[PASS\] (.+?) \(([0-9.]+)s", l)
                if m and ".sh" in m.group(1):
                    acc.setdefault(job, {}).setdefault(m.group(1), []).append(float(m.group(2)))
    with open(TABLE, "w") as f:
        f.write("# Reference seconds per E2E suite and CI job: median [PASS] times of CI runs %s\n" % " ".join(run_ids))
        f.write("# (python3 scripts/e2e-shards.py table <run-id>...). Read by scripts/e2e-shards.py check / rebalance.\n")
        for job in sorted(acc):
            for nm in sorted(acc[job]):
                f.write("%s\t%s\t%.1f\n" % (job, nm, statistics.median(acc[job][nm])))


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "check":
        check()
    elif cmd == "rebalance":
        rebalance()
    elif cmd == "table" and len(sys.argv) > 2:
        table_from_runs(sys.argv[2:])
    else:
        sys.exit(__doc__)
