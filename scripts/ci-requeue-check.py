#!/usr/bin/env python3
"""Check AGENTS.md's merge-queue re-queue exception on one failed run.

    python3 scripts/ci-requeue-check.py <failed-run-url-or-id> [--repo OWNER/NAME]
                                                            [--history N] [--comment]
    python3 scripts/ci-requeue-check.py self-test

AGENTS.md ("Merging"): queueing the same commit again without a change is
allowed only for a platform failure, once per head. This script checks the
four conditions and fails closed on anything it cannot prove:

  1. a job cut by the 3-minute cap: a job of the run that ended `cancelled` /
     `timed_out` after 170..240 s of run time (the 180 s cap plus the runner's
     shutdown; a job cancelled later, e.g. with the whole run, is not a cap cut);
  2. no failing test: no job of the run logged a `[FAIL]` suite block or a
     `FAIL:` gate line (the markers scripts/ci-failure-summary.py reads);
  3. that job's `Set up job` step took over 20 s;
  4. that job's run time is over 1.5 times the median run time of the same job
     over the last --history (default 20) completed merge_group runs of this
     workflow, at least 5 successful samples;
  plus once per head: this is the only merge_group run of this head.

Exit 0 prints the facts the pull-request comment must show — cut by the time
limit or not, the failing-test count, the `Set up job` seconds, the job's run
time — and, with --comment, a ready-to-post comment. Exit 1 refuses with the
failed condition(s); exit 2 is a usage or GitHub API error.
The data comes from the maintainer's authenticated `gh` (`gh api`,
`gh run view --log`), the same machine and token as `gh pr merge`.
"""
import argparse
import datetime
import json
import re
import statistics
import subprocess
import sys

CAP_SECONDS = 180
CAP_BAND = (CAP_SECONDS - 10, CAP_SECONDS + 60)  # the cap plus the runner's shutdown
SETUP_MIN_S = 20          # `Set up job` must take *over* this
MEDIAN_FACTOR = 1.5       # run time must be *over* this times the median
MIN_SAMPLES = 5
DEFAULT_HISTORY = 20
CUT_CONCLUSIONS = ("cancelled", "timed_out")
FAIL_MARKERS = re.compile(r"^(?:\[FAIL\]|FAIL:)")
ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")
TS_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\S+Z ?")


def epoch(ts):
    """GitHub ISO-8601 UTC timestamp -> epoch seconds (None when unset)."""
    if not ts:
        return None
    ts = re.sub(r"\.\d+Z$", "Z", ts)
    try:
        return int(datetime.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ")
                   .replace(tzinfo=datetime.timezone.utc).timestamp())
    except ValueError:
        return None


def seconds_between(started, completed):
    a, b = epoch(started), epoch(completed)
    return None if a is None or b is None else b - a


def job_facts(job):
    """(run seconds, `Set up job` seconds) of one job object from the API."""
    run_s = seconds_between(job.get("started_at"), job.get("completed_at"))
    setup_s = None
    for step in job.get("steps") or []:
        if step.get("name") == "Set up job":
            setup_s = seconds_between(step.get("started_at"), step.get("completed_at"))
            break
    return run_s, setup_s


def is_cap_cut(job):
    run_s, _ = job_facts(job)
    return (job.get("conclusion") in CUT_CONCLUSIONS
            and run_s is not None and CAP_BAND[0] <= run_s <= CAP_BAND[1])


def scan_log(text):
    """The failing-test lines of a `gh run view --log` stream.

    gh prefixes each line with `<job>\\t<step>\\t<ISO timestamp> `; scripts also
    echo their own source (including `echo "FAIL: ..."` strings) into CI logs,
    so only a marker at the start of the *message* counts.
    """
    hits = []
    for line in text.splitlines():
        parts = line.split("\t", 2)
        content = parts[2] if len(parts) == 3 else line
        content = TS_RE.sub("", ANSI_RE.sub("", content))
        if FAIL_MARKERS.match(content):
            hits.append(content[:200])
    return hits


def evaluate(run, jobs, samples, failing, scanned_logs, same_head_runs):
    """The four conditions, on data already fetched. Returns (ok, evidence, problems)."""
    evidence, problems = [], []
    if run.get("event") != "merge_group":
        problems.append("the re-queue exception is about merge queue (merge_group) runs only (this is %r)"
                        % run.get("event"))
    if str(run.get("run_attempt")) != "1":
        problems.append("queue runs are never re-run (run_attempt %s); push a fix and queue again"
                        % run.get("run_attempt"))
    if run.get("conclusion") == "success":
        problems.append("the run did not fail")
    if same_head_runs > 1:
        problems.append("already queued again for this head (%d merge_group runs); the exception is once per head"
                        % same_head_runs)

    cuts = [j for j in jobs if is_cap_cut(j)]
    if not cuts:
        cancelled = ["%s (%ss)" % (j.get("name"), job_facts(j)[0])
                     for j in jobs if j.get("conclusion") in CUT_CONCLUSIONS]
        problems.append("no job was cut by the 3-minute cap (%d..%ds); cancelled jobs: %s"
                        % (CAP_BAND[0], CAP_BAND[1], ", ".join(cancelled) or "none"))
    for job in cuts:
        run_s, setup_s = job_facts(job)
        evidence.append("cut by the 3-minute cap: `%s` ran %ss (%d..%ds band)"
                        % (job.get("name"), run_s, CAP_BAND[0], CAP_BAND[1]))
        if setup_s is None or setup_s <= SETUP_MIN_S:
            problems.append("`Set up job` of `%s` was %ss; the exception needs over %ds (a slow runner)"
                            % (job.get("name"), setup_s, SETUP_MIN_S))
        else:
            evidence.append("`Set up job`: %ss (over %ds)" % (setup_s, SETUP_MIN_S))
        history = samples.get(job.get("name")) or []
        if len(history) < MIN_SAMPLES:
            problems.append("only %d successful samples of `%s` in the last completed queue runs; %d needed"
                            % (len(history), job.get("name"), MIN_SAMPLES))
            continue
        median = statistics.median(history)
        passed = run_s > MEDIAN_FACTOR * median
        evidence.append("run time %ss vs 1.5 x median %ss over %d queue runs: %s"
                        % (run_s, _fmt(median), len(history), "over" if passed else "NOT over"))
        if not passed:
            problems.append("run time of `%s` (%ss) is not over 1.5 x its median (%ss)"
                            % (job.get("name"), run_s, _fmt(median)))

    evidence.append("failing tests: %d (scanned %d job logs)" % (failing, scanned_logs))
    if failing:
        problems.append("%d failing-test marker(s) in the run's logs; a failing test or a size gate is never a platform failure"
                        % failing)
    return not problems, evidence, problems


def _fmt(x):
    return ("%d" % x) if float(x).is_integer() else ("%.1f" % x)


def comment(run, evidence, problems):
    """The markdown block the pull request comment carries (AGENTS.md asks for its facts)."""
    lines = ["**Re-queue check** (`scripts/ci-requeue-check.py`) on [run %s](%s):"
             % (run.get("id"), run.get("html_url")), ""]
    lines += ["- " + e for e in evidence]
    lines.append("")
    if problems:
        lines.append("Verdict: **not a platform failure — do not re-queue**: " + "; ".join(problems) + ".")
    else:
        lines.append("Verdict: **platform failure — queueing this head again is allowed** (AGENTS.md, Merging).")
    return "\n".join(lines)


def _die(msg):
    print("FAIL: " + msg, file=sys.stderr)
    sys.exit(2)


def gh(*args, check=True):
    """Run `gh` and return stdout; with check=False return (rc, stdout, stderr)."""
    proc = subprocess.run(["gh"] + list(args), capture_output=True, text=True,
                          encoding="utf-8", errors="replace")
    if not check:
        return proc.returncode, proc.stdout, proc.stderr
    if proc.returncode != 0:
        _die("`gh %s`: %s" % (" ".join(args), (proc.stderr or proc.stdout).strip()[:400]))
    return proc.stdout


def gh_json(path):
    return json.loads(gh("api", path))


def gh_items(path, key):
    """All items of a paginated `gh api` list endpoint ({"key": [...]} wrapper)."""
    sep = "&" if "?" in path else "?"
    items, page = [], 1
    while True:
        chunk = gh_json("%s%sper_page=100&page=%d" % (path, sep, page))
        batch = chunk.get(key) or []
        items.extend(batch)
        if len(batch) < 100:
            return items
        page += 1


def fetch_run(repo, run_id):
    return gh_json("repos/%s/actions/runs/%s" % (repo, run_id))


def fetch_jobs(repo, run_id):
    return gh_items("repos/%s/actions/runs/%s/jobs" % (repo, run_id), "jobs")


def main(argv):
    if argv[1:] == ["self-test"]:
        self_test()
        return
    ap = argparse.ArgumentParser(
        prog="ci-requeue-check.py",
        description="Check AGENTS.md's merge-queue re-queue exception on one failed run.")
    ap.add_argument("run", help="failed merge_group run URL or id")
    ap.add_argument("--repo", help="OWNER/NAME (default: the URL's, else `gh repo view`)")
    ap.add_argument("--history", type=int, default=DEFAULT_HISTORY,
                    help="completed queue runs the median is taken over (default %d)" % DEFAULT_HISTORY)
    ap.add_argument("--comment", action="store_true",
                    help="also print the markdown block for the pull request comment")
    args = ap.parse_args(argv[1:])

    m = re.search(r"github\.com/([^/]+)/([^/]+)/actions/runs/(\d+)", args.run)
    repo = args.repo or ("%s/%s" % (m.group(1), m.group(2)) if m else None)
    run_id = m.group(3) if m else args.run
    if not run_id.isdigit():
        _die("not a run id or run URL: %r" % args.run)
    if not repo:
        repo = gh("repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner").strip()

    run = fetch_run(repo, run_id)
    print("run %s (%s, attempt %s, %s, head %s)"
          % (run.get("html_url"), run.get("event"), run.get("run_attempt"),
             run.get("conclusion"), (run.get("head_sha") or "")[:8]))
    early = []
    if run.get("event") != "merge_group":
        early.append("the exception is about merge_queue runs only (this is %r)" % run.get("event"))
    if str(run.get("run_attempt")) != "1":
        early.append("queue runs are never re-run (run_attempt %s); push a fix and queue again"
                     % run.get("run_attempt"))
    if run.get("conclusion") == "success":
        early.append("the run did not fail")
    if early:
        for p in early:
            print("::error title=Re-queue check::%s" % p)
        if args.comment:
            print()
            print(comment(run, [], early))
        sys.exit(1)

    jobs = fetch_jobs(repo, run_id)
    failing, scanned, log_errors = 0, 0, []
    for job in jobs:
        if job.get("conclusion") not in ("failure", "cancelled", "timed_out"):
            continue
        if job.get("name") == "CI required":  # a verdict restatement, not a test
            continue
        rc, out, err = gh("run", "view", run_id, "--repo", repo,
                          "--log", "--job", str(job.get("id")), check=False)
        if rc != 0 or not out.strip():
            log_errors.append(str(job.get("name")))
            continue
        scanned += 1
        failing += len(scan_log(out))

    cut_names = {j.get("name") for j in jobs if is_cap_cut(j)}
    samples = {name: [] for name in cut_names}
    head = gh_json("repos/%s/actions/workflows/%s/runs?event=merge_group&head_sha=%s&per_page=100"
                   % (repo, run.get("workflow_id"), run.get("head_sha")))
    head_runs = head.get("workflow_runs") or []
    if cut_names:
        per_page = min(100, max(args.history, 1))
        recent = gh_json("repos/%s/actions/workflows/%s/runs?event=merge_group&status=completed&per_page=%d"
                         % (repo, run.get("workflow_id"), per_page))
        for other in (recent.get("workflow_runs") or [])[:args.history]:
            if str(other.get("id")) == str(run_id):
                continue
            for job in fetch_jobs(repo, other.get("id")):
                if job.get("name") in cut_names and job.get("conclusion") == "success":
                    run_s, _ = job_facts(job)
                    if run_s is not None:
                        samples[job.get("name")].append(run_s)
    same_head_runs = len(head_runs) or 1
    ok, evidence, problems = evaluate(run, jobs, samples, failing, scanned, same_head_runs)
    if log_errors:
        problems.append("could not read the log of %d job(s) (%s); cannot prove there is no failing test"
                        % (len(log_errors), ", ".join(log_errors)))
        ok = False
    for e in evidence:
        print("  " + e)
    for p in problems:
        print("::error title=Re-queue check::%s" % p)
    if args.comment:
        print()
        print(comment(run, evidence, problems))
    if not ok:
        sys.exit(1)
    print("[PASS] platform failure: queueing this head again is allowed (AGENTS.md, Merging)")


def self_test():
    base = 1797000000  # an arbitrary UTC instant

    def iso(offset):
        return datetime.datetime.fromtimestamp(base + offset, datetime.timezone.utc) \
            .strftime("%Y-%m-%dT%H:%M:%SZ")

    def J(job_id=1, name="J", conclusion="cancelled", started=0, dur=187, setup=25):
        steps = []
        if setup is not None:
            steps = [{"name": "Set up job", "started_at": iso(started),
                      "completed_at": iso(started + setup)}]
        return {"id": job_id, "name": name, "conclusion": conclusion,
                "started_at": iso(started), "completed_at": iso(started + dur), "steps": steps}

    def R(event="merge_group", attempt=1, conclusion="cancelled"):
        return {"id": 100, "event": event, "run_attempt": attempt, "conclusion": conclusion,
                "html_url": "https://example.invalid/run/100", "head_sha": "0" * 40,
                "workflow_id": 5, "status": "completed"}

    cases = 0

    def run_eval(run=None, jobs=None, samples=None, failing=0, same_head=1, scanned=0):
        return evaluate(run or R(), jobs if jobs is not None else [J()],
                        samples if samples is not None else {"J": [100] * 6},
                        failing, scanned, same_head)

    def expect(want_ok, want_in=None, **kw):
        nonlocal cases
        cases += 1
        ok, _evidence, problems = run_eval(**kw)
        if ok != want_ok:
            raise SystemExit("self-test: ok=%r, want %r; problems: %s" % (ok, want_ok, problems))
        if want_in and not any(want_in in p for p in problems):
            raise SystemExit("self-test: %r not in %s" % (want_in, problems))

    expect(True)
    expect(False, "Set up job", jobs=[J(setup=2)])
    expect(False, "3-minute cap", jobs=[J(dur=480)])
    expect(False, "median", samples={"J": [135] * 6})
    expect(False, "failing-test", failing=2, scanned=2)
    expect(False, "run_attempt", run=R(attempt=2))
    expect(False, "merge_group", run=R(event="pull_request"))
    expect(False, "once per head", same_head=2)
    expect(False, "samples", samples={"J": [100] * 4})
    expect(True, jobs=[J(conclusion="timed_out", dur=181, setup=21)])
    expect(False, "median", jobs=[J(dur=180)], samples={"J": [120] * 6})  # exactly 1.5x is not *over*
    expect(False, "did not fail", run=R(conclusion="success"))
    # a cap cut plus a collateral cancellation of the whole run is still a cap cut
    expect(True, jobs=[J(), J(job_id=2, name="Other", dur=480)])

    log_cases = [
        ("job\tstep\t2026-12-12T12:07:22.77Z [FAIL] e2e/foo (exit 1)", 1),
        ('job\tstep\t2026-12-12T12:07:22.77Z command -v openssl || { echo "FAIL: missing" }', 0),
        ("job\tstep\t2026-12-12T12:07:22.77Z FAIL: size gate missed", 1),
        ("job\tstep\t2026-12-12T12:07:22.77Z \x1b[31m[FAIL] x\x1b[0m", 1),
        ("job\tstep\t2026-12-12T12:07:22.77Z ok [FAIL] not at the start", 0),
    ]
    for line, want in log_cases:
        got = len(scan_log(line))
        cases += 1
        if got != want:
            raise SystemExit("self-test: scan_log(%r) = %d, want %d" % (line, got, want))

    print("[PASS] ci-requeue-check self-test (%d cases: the four conditions, once-per-head, log markers)"
          % cases)


if __name__ == "__main__":
    main(sys.argv)
