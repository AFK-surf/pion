"""Check the once-per-head platform exception in AGENTS.md section 3.

  python3 scripts/ci-requeue-check.py self-test
  python3 scripts/ci-requeue-check.py check --repo AFK-surf/pion --pr N --head SHA
      [--upstream-fix FIX_SHA] [--json]

Read-only. Run from a trusted checkout before queueing. A PR and its rebased
queue tip each contribute one commit, even when other PRs are ahead of it.

--upstream-fix names a commit that fixed the failing job on the base branch
after the PR's queue run failed (the PR's own patch was not the cause). It
allows queueing again only when every check in decide_upstream_fix holds.
"""
import argparse
import json
import re
import statistics
import subprocess
import sys
from datetime import datetime


def same_change(head, queued):
    tree = head["commit"]["tree"]["sha"]
    if tree and tree == queued["commit"]["tree"]["sha"]:
        return True

    def changed_lines(patch, sha):
        # Compare the changed lines only, in any order: the queue rebases, which moves the
        # line numbers and function names of `@@` headers, the context and, among equal
        # lines, which of them the diff marks.
        lines = sorted(line for line in patch.split("\n") if line[:1] in ("+", "-"))
        if not lines:
            raise ValueError("patch without changed lines for " + sha)
        return lines

    def blob_sha_ok(value):
        return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{40}", value) is not None

    def entries(commit):
        sha = commit["sha"]
        files = commit["files"]
        if not files or len(files) >= 3000:
            raise ValueError("incomplete file list for " + sha)
        by_key = {}
        for f in files:
            key = (f["filename"], f.get("status") or "", f.get("previous_filename") or "")
            if key in by_key:
                raise ValueError("duplicate file entry for " + sha)
            patch = f.get("patch")
            if patch:
                lines = changed_lines(patch, sha)
            elif key[1] in ("added", "removed") and blob_sha_ok(f.get("sha")):
                # GitHub omits patches for large added/removed files; for these statuses
                # the Git blob SHA uniquely identifies every byte and survives rebases.
                lines = None
            else:
                # Missing patches on modified/renamed entries (or invalid blob SHAs)
                # cannot prove equality.
                raise ValueError("incomplete patch for " + sha)
            by_key[key] = (lines, f.get("sha"))
        return sorted(by_key.items())

    head_entries = entries(head)
    queued_entries = entries(queued)
    if [key for key, _ in head_entries] != [key for key, _ in queued_entries]:
        return False

    pair_equal = []
    for (_, (lh, sh)), (_, (lq, sq)) in zip(head_entries, queued_entries):
        if lh is not None and lq is not None:
            pair_equal.append(lh == lq)
        else:
            # At least one side lacked a patch, so entries() already proved status is
            # "added" or "removed" and that side carries a valid lowercase 40-hex blob sha.
            if not blob_sha_ok(sh):
                raise ValueError("incomplete patch for " + head["sha"])
            if not blob_sha_ok(sq):
                raise ValueError("incomplete patch for " + queued["sha"])
            pair_equal.append(sh == sq)
    return all(pair_equal)


def was_queued(head, queued, head_seen, run_created):
    """Whether the queue run `queued`, created at run_created, tested the PR head `head`.

    head_seen is when CI first ran on `head` (None: never). A head that CI saw before the
    queue run is the one that was queued, whatever the patches look like. A head that came
    later is another change if its changed lines differ. Raises when neither is known.
    """
    if head_seen and head_seen < run_created:
        return True
    if same_change(head, queued):
        return True
    if not head_seen:
        raise ValueError("cannot tell whether %s was queued: no CI run of it" % head["sha"])
    return False


def seconds(item):
    def timestamp(key):
        return datetime.fromisoformat(item[key].replace("Z", "+00:00"))

    return (timestamp("completed_at") - timestamp("started_at")).total_seconds()


# Match whole action names. Substrings like "cache" also occur in test names.
PLATFORM = re.compile(
    r"(?:Post )?(?:(?:Run )?(?:actions/(?:checkout|(?:download|upload)-artifact|cache(?:/restore|/save)?)"
    r"|msys2/setup-msys2)@[\w./-]+|Set up job|setup-msys2|Checkout|Cache|"
    r"(?:Download|Upload) (?:artifact|prebuilt (?:Linux|Windows|macOS) (?:ARM64|x86_64) out/"
    r"|(?:macOS ARM64|Linux x86_64) fixed-point SSA|the Zig-cross-compiled (?:Windows executables?|amd64_win executable))"
    r"|Upload Linux x86_64 fixed-point SSA for the cross-host parity check"
    r"|Record job start(?: \(Defender, Python\))?|Restore (?:UCRT64|CLANGARM64) toolchain cache"
    r"|(?:Start|Join) background checkout"
    r"|Checkout repository \(bounded fetch with retry\)"
    r"|Restore pinned Zig and its libraries \((?:prep|e2e, shard 1)\)|Restore cached Linux x86_64 pionc"
    r"|Restore Rust wasmi host cache \(shard 0\))", re.I)
VERDICT = "Verdict (changes guard, allowed skips, no queue re-run)"


def classify(job, medians):
    steps = job["steps"]
    result = job["conclusion"]
    if result not in ("failure", "cancelled", "timed_out"):
        return False, "unexpected job conclusion %r" % result
    if steps == [] and result == "failure":
        return True, "runner lost before any step"
    if steps == []:
        # A cancel before any step is a person or the queue, not a lost runner.
        return False, "%s before any step" % result
    failed = [s["name"] for s in steps if s["conclusion"] == "failure"]
    unknown = [name for name in failed if not PLATFORM.fullmatch(name)]
    if unknown:
        return False, "failed step(s): " + ", ".join(unknown)
    if any(s["conclusion"] not in ("success", "skipped", "failure", "cancelled", "timed_out")
           for s in steps):
        return False, "unknown step conclusion"
    if failed and result in ("failure", "cancelled"):
        return True, "platform failure: " + ", ".join(failed)
    duration = seconds(job)
    cut_steps = [s for s in steps if s["conclusion"] in ("cancelled", "timed_out")]
    if failed or result not in ("cancelled", "timed_out") or duration < 175:
        return False, "no qualifying timeout (%gs)" % duration
    if not cut_steps:
        last = steps[-1]
        if last["name"] == "Complete job" and last["conclusion"] == "success":
            try:
                last_dur = seconds(last)
                before_end = seconds({"started_at": job["started_at"], "completed_at": last["completed_at"]})
                stall = seconds({"started_at": last["completed_at"], "completed_at": job["completed_at"]})
            except (KeyError, AttributeError, TypeError, ValueError):
                return False, "missing or invalid step timestamps"
            if last_dur < 0 or before_end < 0 or stall < 0:
                return False, "negative step duration"
            if stall >= 60:
                return True, "runner lost after Complete job (%gs stall of %gs)" % (stall, duration)
        return False, "no qualifying timeout (%gs)" % duration
    median = medians.get(job["name"])
    # Only credit completed platform work before the first cut, never cleanup.
    before = steps[:steps.index(cut_steps[0])]
    platform = [s for s in before if s["conclusion"] == "success" and PLATFORM.fullmatch(s["name"])]
    try:
        cuts = [(s, seconds(s)) for s in cut_steps]
        times = [(s, seconds(s)) for s in platform]
    except (KeyError, AttributeError, TypeError, ValueError):
        return False, "missing or invalid step timestamps"
    if any(t < 0 for _, t in cuts + times):
        return False, "negative step duration"
    tests = [t for s, t in cuts if not PLATFORM.fullmatch(s["name"])]
    cut_dur = sum(t for _, t in cuts)
    if not tests and cut_dur >= 60:
        return True, "platform timeout: " + ", ".join(s["name"] for s in cut_steps) + \
            " (%gs of %gs)" % (cut_dur, duration)
    setup = next((t for s, t in times if s["name"] == "Set up job"), 0)
    outlier = median is not None and 0 < 1.5 * median < duration
    plat_dur = sum(t for _, t in times)
    if outlier and tests and plat_dur >= 90 and sum(tests) < 30 and duration - plat_dur < median:
        return True, "platform-starved: platform=%gs, cut=%gs, duration=%gs, median=%s" % (
            plat_dur, sum(tests), duration, median)
    slow = outlier and setup > 20
    return slow, "duration=%gs, failed tests=0, setup=%gs, median=%s" % (duration, setup, median)


def propagated(job):
    # CI required propagates an upstream failure. It is never evidence
    # for an exception on its own. Inspect any other failing step normally.
    if job["name"] != "CI required" or job["conclusion"] != "failure":
        return False
    errors = [(s["name"], s["conclusion"]) for s in job["steps"]
              if s["conclusion"] not in ("success", "skipped")]
    return errors == [(VERDICT, "failure")]


def decide(matches, jobs, medians):
    if not matches:
        return True, "no matching failed merge_group run"
    if len(matches) > 1:
        return False, "once per head: multiple failures " + ", ".join(matches)
    details = []
    allowed = True
    for job in jobs:
        if job["conclusion"] in ("success", "skipped"):
            continue
        if propagated(job):
            continue
        ok, reason = classify(job, medians)
        allowed &= ok
        details.append(job["name"] + ": " + reason)
    return allowed and bool(details), matches[0] + " " + ("; ".join(details) or "no failure evidence")


def leaf(name):
    # A reusable workflow's job is named "<caller> / <job>", and the caller
    # differs between the queue ("macOS ARM64") and a pull request
    # ("macOS ARM64 (on demand)").
    return name.rsplit(" / ", 1)[-1]


def green(names, runs):
    """Names in `names` without a successful job in `runs` (or with a failed one)."""
    missing = []
    for name in names:
        seen = [j["conclusion"] for run in runs for j in run["jobs"] if leaf(j["name"]) == leaf(name)]
        if "success" not in seen or any(c not in ("success", "skipped") for c in seen):
            missing.append(name)
    return missing


def label(name):
    # ci-macos.yml runs when its label is added, never on a push; ci.yml reads the
    # labels a pull request has when it is pushed.
    for word, hint in (("Windows", "label ci:windows, then push"),
                       ("macOS", "push, then add/re-add label ci:macos"),
                       ("ARM64", "label ci:arm64, then push")):
        if word in name:
            return " (%s)" % hint
    return ""


def decide_upstream_fix(fix, evidence):
    """Allow a re-queue when a later base-branch commit fixed the failing jobs.

    evidence (gathered read-only by check, or built by self_test):
      failed_jobs   jobs of the latest matching failed merge_group run
      fix_in_base   compare status of base...fix (fix must be in the base)
      runs_vs_fix   [(run url, compare status of run.head_sha...fix)] for every match
      head_vs_fix   compare status of fix...head (head must contain fix)
      same_patch    whether head's patch equals fix's (None: cannot tell)
      fix_files     number of files fix changes
      fix_runs      completed ci.yml merge_group/push runs of fix: {event, conclusion, jobs}
      head_runs     completed pull_request runs of head: {path, run_attempt, jobs}
    Fail closed: any missing invariant denies.
    """
    if not fix or not re.fullmatch("[0-9a-f]{40}", fix):
        return False, "upstream fix: expected a full lowercase commit SHA"
    if evidence["fix_in_base"] not in ("identical", "behind"):
        return False, "upstream fix %s is not on the base branch (%s)" % (fix, evidence["fix_in_base"])
    if not evidence["runs_vs_fix"]:
        return False, "upstream fix: no failed queue run to compare"
    for url, status in evidence["runs_vs_fix"]:
        if status not in ("ahead", "diverged"):
            return False, "upstream fix %s was already in %s (%s): the failure is not fixed" % (fix, url, status)
    if evidence["head_vs_fix"] != "ahead":
        return False, "head is not rebased onto upstream fix %s (%s)" % (fix, evidence["head_vs_fix"])
    if not evidence["fix_files"]:
        return False, "upstream fix %s changes no file" % fix
    if evidence["same_patch"] is not False:
        return False, "upstream fix %s carries the head's own patch (or it cannot be compared)" % fix
    names = [j["name"] for j in evidence["failed_jobs"]
             if j["conclusion"] not in ("success", "skipped") and not propagated(j)]
    if not names:
        return False, "upstream fix: the failed queue run has no failed job"
    fix_runs = [r for r in evidence["fix_runs"]
                if r["event"] in ("merge_group", "push") and r["conclusion"] == "success"]
    if not any(not green(names, [r]) for r in fix_runs):
        return False, "upstream fix %s has no successful ci.yml run that ran: %s" % (fix, ", ".join(names))
    head_runs = [r for r in evidence["head_runs"] if r["run_attempt"] == 1 and r["path"] in (
        ".github/workflows/ci.yml", ".github/workflows/ci-macos.yml")]
    missing = green(names, head_runs)
    if missing:
        return False, "head's pull_request CI did not run green: " + ", ".join(
            name + label(name) for name in missing)
    return True, "upstream fix %s on the base branch after %s; head contains it and passed: %s" % (
        fix, ", ".join(url for url, _ in evidence["runs_vs_fix"]), ", ".join(names))


def check(repo, pr, head, upstream_fix=None):
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", repo) or pr <= 0 or not re.fullmatch("[0-9a-fA-F]{40}", head):
        raise ValueError("expected owner/repo, positive PR number and full commit SHA")
    if upstream_fix is not None and not re.fullmatch("[0-9a-f]{40}", upstream_fix):
        raise ValueError("expected a full lowercase commit SHA for --upstream-fix")

    def api(path, *options):
        return json.loads(subprocess.check_output(
            ["gh", "api", *options, "repos/" + repo + "/" + path], timeout=30, text=True))

    def listing(path, key):
        rows = []
        for page in range(1, 11):
            data = api("%s&per_page=100&page=%d" % (path, page))
            rows.extend(data[key])
            if len(rows) == data["total_count"]:
                return rows
            if not data[key]:
                break
        raise ValueError("incomplete " + key + " history")

    def commit(sha):
        pages = api("commits/%s?per_page=100" % sha, "--paginate", "--slurp")
        if not pages:
            raise ValueError("missing commit " + sha)
        return dict(pages[0], files=[f for page in pages for f in page["files"]])

    def jobs(run):
        return listing("actions/runs/%d/jobs?filter=latest" % run["id"], "jobs")

    def status(base, tip):
        return api("compare/%s...%s?per_page=1" % (base, tip))["status"]

    def upstream(fix, matches, candidate, base, reason):
        latest = max(matches, key=lambda r: (r["created_at"], r["id"]))
        fix_commit = commit(fix)
        try:
            same = same_change(candidate, fix_commit)
        except ValueError:
            same = None
        fix_runs = [dict(r, jobs=jobs(r)) for r in listing(
            "actions/workflows/ci.yml/runs?head_sha=%s&status=completed" % fix, "workflow_runs")
            if r["event"] in ("merge_group", "push") and r["conclusion"] == "success"]
        head_runs = [dict(r, jobs=jobs(r)) for r in listing(
            "actions/runs?head_sha=%s&event=pull_request&status=completed" % head, "workflow_runs")
            if r["run_attempt"] == 1]
        ok, why = decide_upstream_fix(fix, dict(
            failed_jobs=jobs(latest),
            fix_in_base=status(base, fix),
            runs_vs_fix=[(r["html_url"], status(r["head_sha"], fix)) for r in matches],
            head_vs_fix=status(fix, head),
            same_patch=same,
            fix_files=len(fix_commit["files"]),
            fix_runs=fix_runs,
            head_runs=head_runs))
        return ok, reason + "; " + why

    runs = "actions/workflows/ci.yml/runs?event=merge_group"
    pull = api("pulls/%d" % pr)
    created = pull["created_at"]
    history = listing(runs + "&status=completed&created=%3E%3D" + created, "workflow_runs")
    matches = []
    candidate = None
    for run in history:
        if not re.fullmatch(r"gh-readonly-queue/.+/pr-%d-.+" % pr, run["head_branch"]):
            continue
        if run["conclusion"] in ("success", "skipped") and run["run_attempt"] == 1:
            continue
        if candidate is None:
            candidate = commit(head)
            seen = min((r["created_at"] for r in listing(
                "actions/runs?head_sha=" + head.lower(), "workflow_runs")), default=None)
        if was_queued(candidate, commit(run["head_sha"]), seen, run["created_at"]):
            if run["run_attempt"] != 1:
                return False, run["html_url"] + " queue run was re-run"
            matches.append(run)

    # Allow inspection of a past failure but never authorize a stale head.
    current = pull["head"]["sha"] == head.lower()
    if not current and not matches:
        return False, "head does not match the PR"
    failed = jobs(matches[0]) if len(matches) == 1 else []
    medians = {}
    if any(j["conclusion"] in ("failure", "cancelled", "timed_out") and j["steps"]
           and not any(s["conclusion"] == "failure" for s in j["steps"]) for j in failed):
        samples = {}
        for run in api(runs + "&status=success&per_page=10")["workflow_runs"]:
            for job in jobs(run):
                if job["conclusion"] == "success":
                    samples.setdefault(job["name"], []).append(seconds(job))
        medians = {name: statistics.median(times) for name, times in samples.items()}
    allowed, reason = decide([r["html_url"] for r in matches], failed, medians)
    if not allowed and matches and upstream_fix:
        allowed, reason = upstream(upstream_fix, matches, candidate, pull["base"]["ref"], reason)
    if allowed and not current:
        return False, "head does not match the PR: " + reason
    return allowed, reason


def self_test():
    def commit(tree, patch):
        return {"sha": tree, "commit": {"tree": {"sha": tree}}, "files": [{"filename": "a", "patch": "+" + patch}]}

    def step(name, result="failure"):
        return {"name": name, "conclusion": result}

    def timed(duration):
        return {"started_at": "2026-01-01T00:00:00Z",
                "completed_at": "2026-01-01T00:%02d:%02dZ" % divmod(duration, 60)}

    def job(*steps, result="failure", duration=60):
        return dict(timed(duration), name="lane", conclusion=result, steps=list(steps))

    def slow(duration=180, setup=21, extra=()):
        return job(dict(step("Set up job", "success"), **timed(setup)),
                   dict(step("Run tests", "cancelled"), **timed(90)), *extra, result="cancelled", duration=duration)

    def msys2(duration=190, cut=159, extra=()):
        return job(dict(step("Set up job", "success"), **timed(1)),
                   dict(step("Run msys2/setup-msys2@3c51bf6", "cancelled"), **timed(cut)),
                   *extra, result="cancelled", duration=duration)

    # Windows x86_64 bootstrap in merge_group run 50535292266.
    def starved(checkout=59, cache=56, cut=23, post=20, duration=219, extra=()):
        def ok(name, elapsed):
            return dict(step(name, "success"), **timed(elapsed))

        return job(ok("Set up job", 9), ok("Record job start", 20),
                   ok("Run actions/checkout@v4", checkout), ok("Run msys2/setup-msys2@v2", 7),
                   ok("Restore UCRT64 toolchain cache", cache),
                   dict(step("test-windows", "cancelled"), **timed(cut)),
                   ok("Post Run actions/checkout@v4", post), *extra,
                   result="cancelled", duration=duration)

    head = commit("A", "p")
    rebased = commit("B", "p")
    changed = commit("C", "q")
    test = job(step("Run tests"))
    platform = job(step("Run msys2/setup-msys2@v2"))
    verdict = dict(job(step(VERDICT)), name="CI required")
    cases = [
        ("first queue", [], [], True),
        ("changed", [changed], [test], True),
        ("same tree", [commit("A", "q")], [test], False),
        ("rebased", [rebased], [test], False),
        ("size gate", [head], [job(step("Check size"))], False),
        ("setup", [head], [platform, verdict], True),
        ("second retry", [head, rebased], [platform], False),
        ("slow", [head], [slow()], True),
        ("short", [head], [slow(174)], False),
        ("failed test", [head], [slow(extra=[step("E2E")])], False),
        ("fast setup", [head], [slow(setup=20)], False),
        ("median boundary", [head], [slow(177)], False),
        ("unknown", [head], [job(step("Other"))], False),
        ("mixed", [head], [platform, test], False),
        ("mixed steps", [head], [job(step("Checkout"), step("Cache test"))], False),
        ("bounded checkout", [head], [job(step("Checkout repository (bounded fetch with retry)"))], True),
        ("lost runner", [head], [job()], True),
        ("artifact", [head], [job(step("Download artifact"))], True),
        ("unknown verdict", [head], [platform, dict(job(step("Check")), name="CI required")], False),
        ("verdict alone", [head], [verdict], False),
        ("no median", [head], [dict(slow(), name="new lane")], False),
        ("cancelled before steps", [head], [job(result="cancelled")], False),
        ("cancelled, nothing cut", [head], [job(dict(step("Set up job", "success"), **timed(21)),
                                                step("Run tests", "success"),
                                                result="cancelled", duration=180)], False),
        ("timed out", [head], [dict(slow(), conclusion="timed_out")], True),
        ("platform timeout", [head], [msys2()], True),
        ("platform timed_out", [head], [dict(msys2(), conclusion="timed_out")], True),
        ("platform cancelled by hand", [head], [msys2(duration=100, cut=60)], False),
        ("platform cut short", [head], [msys2(cut=59)], False),
        ("upload cut after tests", [head], [job(
            dict(step("Set up job", "success"), **timed(1)),
            dict(step("Run tests", "success"), **timed(170)),
            dict(step("Upload artifact", "cancelled"), **timed(9)),
            result="cancelled", duration=180)], False),
        ("platform and test cut", [head], [msys2(extra=[step("Run tests", "cancelled")])], False),
        ("platform without timestamps", [head], [job(
            dict(step("Set up job", "success"), **timed(1)),
            step("Run msys2/setup-msys2@v2", "cancelled"),
            result="cancelled", duration=190)], False),
    ]
    for name, history, jobs, expected in cases:
        matches = ["run" for entry in history if same_change(head, entry)]
        actual, why = decide(matches, jobs, {"lane": 118})
        if actual != expected:
            sys.exit("[FAIL] %s: %s" % (name, why))

    # Queue run 51687580957 of #1396: rebased over a change above it in the same file.
    def patched(patch, **more):
        return {"sha": "s", "commit": {"tree": {"sha": patch}},
                "files": [dict({"filename": "SPEC.md", "status": "modified", "patch": patch}, **more)]}

    before, after = "2026-01-01T00:00:00Z", "2026-01-01T02:00:00Z"
    queued_at = "2026-01-01T01:00:00Z"
    old = patched("@@ -6306,2 +6306,3 @@ fn a\n x\n+new\n y")
    moved = patched("@@ -6325,2 +6325,3 @@ fn b\n z\n+new\n y")
    slid = patched("@@ -1 +1,3 @@\n+a\n+b\n a")
    slid2 = patched("@@ -1 +1,3 @@\n a\n+b\n+a")
    other = patched("@@ -6306,2 +6306,3 @@ fn a\n x\n+fixed\n y")
    queue = [
        ("moved lines", old, moved, after, True),
        ("moved lines, head never seen", old, moved, None, True),
        ("equal lines marked differently", slid, slid2, after, True),
        ("new head", old, other, after, False),
        ("added, not removed", old, patched("@@ -1 +1 @@\n-new"), after, False),
        ("other file", old, patched("@@ -1 +1 @@\n+new", filename="x"), after, False),
        ("mode of change", old, patched("@@ -1 +1 @@\n+new", status="added"), after, False),
        ("queued head, unlike patch", old, other, before, True),
        ("queued head, no patch", old, patched(None), before, True),
        ("unlike patch, head never seen", old, other, None, ValueError),
        ("no patch", old, patched(None), after, ValueError),
        ("no changed line", old, patched("@@ -1 +1 @@\n x"), after, ValueError),
    ]
    for name, mine, theirs, seen, expected in queue:
        try:
            actual = was_queued(mine, theirs, seen, queued_at)
        except ValueError:
            actual = ValueError
        if actual != expected:
            sys.exit("[FAIL] %s: %s" % (name, actual))

    # Large added/removed files omit `patch` in the GitHub commits API (e.g. #1641).
    def with_files(tree, files, sha=None):
        return {"sha": sha or tree, "commit": {"tree": {"sha": tree}}, "files": files}

    sha1, sha2 = "1" * 40, "2" * 40
    large_add = {"filename": "scripts/big.py", "status": "added", "patch": None, "sha": sha1}
    large_add_other = dict(large_add, sha=sha2)
    large_add_patched = dict(large_add, patch="@@ -0,0 +1 @@\n+x")
    large_add_patched_other = dict(large_add_other, patch="@@ -0,0 +1 @@\n+y")
    large_rm = {"filename": "scripts/big.py", "status": "removed", "patch": None, "sha": sha1}
    large_rm_other = dict(large_rm, sha=sha2)
    large_mod = {"filename": "scripts/big.py", "status": "modified", "patch": None, "sha": sha1}
    large_cases = [
        ("large added, same sha",
         with_files("LA1", [large_add], "h1"), with_files("LA2", [large_add], "q1"), after, True),
        ("large added, diff sha",
         with_files("LA1", [large_add], "h1"), with_files("LA2", [large_add_other], "q1"), after, False),
        ("large added, head patched queued none, same sha",
         with_files("LA1", [large_add_patched], "h1"), with_files("LA2", [large_add], "q1"), after, True),
        ("large added, head none queued patched, same sha",
         with_files("LA1", [large_add], "h1"), with_files("LA2", [large_add_patched], "q1"), after, True),
        ("large added, head patched queued none, diff sha",
         with_files("LA1", [large_add_patched], "h1"), with_files("LA2", [large_add_other], "q1"), after, False),
        ("large added, head none queued patched, diff sha",
         with_files("LA1", [large_add], "h1"), with_files("LA2", [large_add_patched_other], "q1"), after, False),
        ("large removed, same sha",
         with_files("LR1", [large_rm], "h1"), with_files("LR2", [large_rm], "q1"), after, True),
        ("large removed, diff sha",
         with_files("LR1", [large_rm], "h1"), with_files("LR2", [large_rm_other], "q1"), after, False),
        ("large added, missing sha",
         with_files("LE1", [{"filename": "scripts/big.py", "status": "added", "patch": None}], "h1"),
         with_files("LE2", [large_add], "q1"), after, "incomplete patch for h1"),
        ("large added, queued invalid sha",
         with_files("LE1", [large_add], "h1"),
         with_files("LE2", [dict(large_add, sha="1" * 39)], "q1"), after, "incomplete patch for q1"),
        ("large added, uppercase sha",
         with_files("LE1", [dict(large_add, sha="A" * 40)], "h1"),
         with_files("LE2", [large_add], "q1"), after, "incomplete patch for h1"),
        ("large added, sha with newline",
         with_files("LE1", [dict(large_add, sha=sha1 + "\n")], "h1"),
         with_files("LE2", [large_add], "q1"), after, "incomplete patch for h1"),
        ("modified without patch despite valid sha",
         with_files("LM1", [large_mod], "h1"), with_files("LM2", [large_mod], "q1"), after, "incomplete patch for h1"),
        ("empty files list",
         with_files("EF1", [], "h1"), with_files("EF2", [large_add], "q1"), after, "incomplete file list for h1"),
        ("duplicate file key",
         with_files("DK1", [large_add, large_add], "h1"), with_files("DK2", [large_add], "q1"), after,
         "duplicate file entry for h1"),
        ("mismatch then uncomparable modified file",
         with_files("MM1", [large_add, dict(large_mod, filename="scripts/other.py")], "h1"),
         with_files("MM2", [large_add_other,
                            {"filename": "scripts/other.py", "status": "modified", "patch": "@@ -1 +1 @@\n+z"}], "q1"),
         after, "incomplete patch for h1"),
        ("mismatch then patched added file missing sha",
         with_files("MS1", [large_add,
                            {"filename": "scripts/other.py", "status": "added", "patch": "@@ -0,0 +1 @@\n+z"}], "h1"),
         with_files("MS2", [large_add_other,
                            {"filename": "scripts/other.py", "status": "added", "patch": None, "sha": sha1}], "q1"),
         after, "incomplete patch for h1"),
        ("renamed binary modified without patch",
         with_files("RB1", [{"filename": "new.bin", "status": "modified", "patch": None, "sha": sha1}], "h1"),
         with_files("RB2", [{"filename": "old.bin", "status": "modified", "patch": None, "sha": sha1}], "q1"),
         after, "incomplete patch for h1"),
        ("partial overlap with modified without patch",
         with_files("PO1", [{"filename": "a.txt", "status": "modified", "patch": "@@ -1 +1 @@\n+z"},
                            {"filename": "old.bin", "status": "modified", "patch": None, "sha": sha1}], "h1"),
         with_files("PO2", [{"filename": "a.txt", "status": "modified", "patch": "@@ -1 +1 @@\n+z"},
                            {"filename": "new.bin", "status": "modified", "patch": None, "sha": sha1}], "q1"),
         after, "incomplete patch for h1"),
        ("disjoint added without sha",
         with_files("DA1", [{"filename": "scripts/big.py", "status": "added", "patch": None}], "h1"),
         with_files("DA2", [{"filename": "std/tls/a.pion", "status": "modified", "patch": "@@ -1 +1 @@\n+z"}], "q1"),
         after, "incomplete patch for h1"),
    ]
    for name, mine, theirs, seen, expected in large_cases:
        try:
            actual = was_queued(mine, theirs, seen, queued_at)
        except ValueError as exc:
            actual = str(exc)
        if actual != expected:
            sys.exit("[FAIL] %s: %r" % (name, actual))
    disjoint_left = with_files("DJ1", [large_add], "h1")
    disjoint_right = with_files("DJ2", [{"filename": "std/tls/a.pion", "status": "modified",
                                         "patch": "@@ -1 +1 @@\n+z"}], "q1")
    if same_change(disjoint_left, disjoint_right) is not False:
        sys.exit("[FAIL] disjoint large added vs modified")

    if decide(["run", "retry"], [starved()], {"lane": 117})[0]:
        sys.exit("[FAIL] platform-starved second retry")
    missing = starved()
    del missing["steps"][5]["completed_at"]
    starvation = [
        ("Windows bootstrap", starved(), 117, True),
        ("cut boundary", starved(cut=30), 117, False),
        ("multiple cuts", starved(extra=[dict(step("E2E", "timed_out"), **timed(12))]), 117, False),
        ("platform boundary", starved(checkout=10, cache=44, duration=190), 117, True),
        ("short platform", starved(checkout=10, cache=43, post=0, duration=190), 117, False),
        ("slow cleanup", starved(checkout=10, cache=20, post=85, duration=180), 117, False),
        ("missing cut end", missing, 117, False),
        ("missing second cut", starved(extra=[step("Checkout", "cancelled")]), 117, False),
        ("no baseline", starved(), None, False),
        ("remaining time equals median", starved(), 68, False),
        ("failed test", starved(extra=[step("E2E")]), 117, False),
        ("slow test", starved(cut=35), 117, False),
    ]
    for name, lane, median, expected in starvation:
        actual, why = decide(["run"], [lane], {"lane": median})
        if actual != expected or (expected and "platform-starved:" not in why):
            sys.exit("[FAIL] %s: %s" % (name, why))

    # Run 50841217143: the runner disappeared after reporting success.
    def completed(finish=120, duration=714, result="cancelled"):
        last = dict(step("Complete job", "success"), **timed(finish))
        last["started_at"] = timed(finish - 1)["completed_at"]
        return job(step("E2E", "success"), step("Cleanup", "skipped"), last,
                   result=result, duration=duration)

    no_end = completed()
    del no_end["steps"][-1]["completed_at"]
    no_start = completed()
    del no_start["steps"][-1]["started_at"]
    backwards = completed()
    backwards["steps"][-1]["started_at"] = timed(121)["completed_at"]
    early = completed()
    early["started_at"] = timed(121)["completed_at"]
    extra = completed()
    extra["steps"].append(step("Cleanup", "success"))
    skipped = completed()
    skipped["steps"][-1]["conclusion"] = "skipped"
    failed_test = completed()
    failed_test["steps"][0] = step("E2E")
    post_complete = [
        ("cancel after completion", completed(), True),
        ("timeout after completion", completed(result="timed_out"), True),
        ("60s stall", completed(120, 180), True),
        ("59s stall", completed(121, 180), False),
        ("short job despite stall", completed(114, 174), False),
        ("missing completion end", no_end, False),
        ("missing completion start", no_start, False),
        ("negative completion duration", backwards, False),
        ("negative stall", completed(715), False),
        ("completion before job start", early, False),
        ("step after completion", extra, False),
        ("skipped completion", skipped, False),
        ("failed test before completion", failed_test, False),
    ]
    for name, lane, expected in post_complete:
        actual, why = decide(["run"], [lane], {})
        if actual != expected or (expected and "runner lost after Complete job" not in why):
            sys.exit("[FAIL] %s: %s" % (name, why))
    actual, why = decide(["run", "retry"], [completed()], {})
    if actual or "once per head" not in why:
        sys.exit("[FAIL] repeated stall: " + why)

    # --upstream-fix: a queue run failed on a job the base branch fixed later.
    fix = "d" * 40
    win = "Windows ARM64 (native bootstrap)"
    mac = "macOS ARM64 E2E (shard 0/3)"
    failed = [dict(job(step("test-windows")), name=win),
              dict(job(step("Run E2E")), name="macOS ARM64 / " + mac),
              dict(job(step("Checkout", "success")), name="Linux", conclusion="success"),
              verdict]

    def run(*names, result="success", **extra):
        return dict(extra, jobs=[{"name": n, "conclusion": result} for n in names])

    def evidence(**change):
        base = dict(
            failed_jobs=failed, fix_in_base="behind", runs_vs_fix=[("run", "diverged")],
            head_vs_fix="ahead", same_patch=False, fix_files=1,
            fix_runs=[run(win, "macOS ARM64 / " + mac, event="merge_group", conclusion="success")],
            head_runs=[run(win, path=".github/workflows/ci.yml", run_attempt=1),
                       run("macOS ARM64", result="skipped", path=".github/workflows/ci.yml",
                           run_attempt=1),
                       run("macOS ARM64 (on demand) / " + mac, path=".github/workflows/ci-macos.yml",
                           run_attempt=1)])
        base.update(change)
        return base

    def head_runs(win_result="success", attempt=1):
        return [run(win, result=win_result, path=".github/workflows/ci.yml", run_attempt=attempt),
                run("macOS ARM64 (on demand) / " + mac, path=".github/workflows/ci-macos.yml",
                    run_attempt=1)]

    upstream = [
        ("upstream fix", fix, evidence(), True),
        ("upstream fix in main", fix, evidence(fix_in_base="identical"), True),
        ("short fix sha", fix[:12], evidence(), False),
        ("fix not in main", fix, evidence(fix_in_base="ahead"), False),
        ("fix diverged from main", fix, evidence(fix_in_base="diverged"), False),
        ("no queue run", fix, evidence(runs_vs_fix=[]), False),
        ("second retry", fix, evidence(runs_vs_fix=[("run", "diverged"), ("run2", "behind")]), False),
        ("fix was queued", fix, evidence(runs_vs_fix=[("run", "identical")]), False),
        ("head not rebased", fix, evidence(head_vs_fix="diverged"), False),
        ("head is fix", fix, evidence(head_vs_fix="identical"), False),
        ("same patch", fix, evidence(same_patch=True), False),
        ("patch unknown", fix, evidence(same_patch=None), False),
        ("empty fix", fix, evidence(fix_files=0), False),
        ("fix skipped job", fix, evidence(fix_runs=[run(win, "macOS ARM64 / " + mac, result="skipped",
                                                        event="push", conclusion="success")]), False),
        ("fix run failed", fix, evidence(fix_runs=[run(win, "macOS ARM64 / " + mac,
                                                       event="merge_group", conclusion="failure")]), False),
        ("fix split runs", fix, evidence(fix_runs=[
            run(win, event="push", conclusion="success"),
            run("macOS ARM64 / " + mac, event="merge_group", conclusion="success")]), False),
        ("fix pull_request run", fix, evidence(fix_runs=[run(win, "macOS ARM64 / " + mac,
                                                             event="pull_request", conclusion="success")]),
         False),
        ("head skipped job", fix, evidence(head_runs=head_runs("skipped")), False),
        ("head job failed", fix, evidence(head_runs=head_runs("failure")), False),
        ("head job re-run", fix, evidence(head_runs=head_runs(attempt=2)), False),
        ("head green twice", fix, evidence(head_runs=head_runs() + head_runs()), True),
        ("head green and red", fix, evidence(head_runs=head_runs() + head_runs("failure")), False),
        ("head other workflow", fix, evidence(head_runs=[dict(r, path=".github/workflows/x.yml")
                                                         for r in head_runs()]), False),
        ("only verdict failed", fix, evidence(failed_jobs=[verdict]), False),
    ]
    for name, sha, proof, expected in upstream:
        actual, why = decide_upstream_fix(sha, proof)
        if actual != expected:
            sys.exit("[FAIL] %s: %s" % (name, why))
    _, why = decide_upstream_fix(fix, evidence(head_runs=head_runs("skipped")))
    if win not in why or "ci:windows" not in why:
        sys.exit("[FAIL] missing job named: " + why)

    hints = [
        (win, " (label ci:windows, then push)"),
        (mac, " (push, then add/re-add label ci:macos)"),
        ("macOS ARM64 / " + mac, " (push, then add/re-add label ci:macos)"),
        ("Linux ARM64 E2E", " (label ci:arm64, then push)"),
        ("Linux x86_64", ""),
    ]
    for name, expected in hints:
        if label(name) != expected:
            sys.exit("[FAIL] label hint of %s: %r" % (name, label(name)))
    _, why = decide_upstream_fix(fix, evidence(head_runs=head_runs()[:1]))
    if mac + " (push, then add/re-add label ci:macos)" not in why:
        sys.exit("[FAIL] missing macOS job named: " + why)
    print("[PASS] ci-requeue-check: %d cases" % (len(cases) + len(queue) + len(large_cases) + 1 +
                                                len(starvation) + 1 + len(post_complete) + 1 +
                                                len(upstream) + 1 + len(hints) + 1))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("self-test")
    command = commands.add_parser("check")
    command.add_argument("--repo", required=True)
    command.add_argument("--pr", required=True, type=int)
    command.add_argument("--head", required=True)
    command.add_argument("--upstream-fix", default=None, metavar="FIX_SHA")
    command.add_argument("--json", action="store_true")
    args = parser.parse_args()
    if args.command == "self-test":
        return self_test()
    try:
        allow, reason = check(args.repo, args.pr, args.head, args.upstream_fix)
    except (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError, AttributeError) as exc:
        allow, reason = False, "cannot verify queue history: %s" % exc
    decision = "ALLOW" if allow else "DENY"
    print(json.dumps(dict(decision=decision, reason=reason)) if args.json else decision + ": " + reason)
    return 0 if allow else 1


if __name__ == "__main__":
    sys.exit(main())
