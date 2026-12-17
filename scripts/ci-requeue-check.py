"""Check the once-per-head platform exception in AGENTS.md section 3.

  python3 scripts/ci-requeue-check.py self-test
  python3 scripts/ci-requeue-check.py check --repo AFK-surf/pion --pr N --head SHA [--json]

Read-only. Run from a trusted checkout before queueing. A PR and its rebased
queue tip each contribute one commit, even when other PRs are ahead of it.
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

    def patches(commit):
        # Missing patches (binary or truncated diffs) cannot prove a change.
        files = commit["files"]
        if not files or len(files) >= 3000 or any(not f.get("patch") for f in files):
            raise ValueError("incomplete patch for " + commit["sha"])
        return sorted((f["filename"], f["patch"]) for f in files)

    return patches(head) == patches(queued)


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
    r"|Restore Rust wasmi host cache \(shard 0\))", re.I)
VERDICT = "Verdict (changes guard, allowed skips, no queue re-run)"


def classify(job, medians):
    steps = job["steps"]
    result = job["conclusion"]
    if result not in ("failure", "cancelled", "timed_out"):
        return False, "unexpected job conclusion %r" % result
    if steps == [] and result in ("failure", "cancelled"):
        return True, "runner lost before any step"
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
    setup = next((seconds(s) for s in steps if s["name"] == "Set up job"
                  and s["conclusion"] == "success"), 0)
    median = medians.get(job["name"])
    slow = duration >= 175 and setup > 20 and median is not None and 0 < 1.5 * median < duration
    return slow, "duration=%gs, failed tests=0, setup=%gs, median=%s" % (duration, setup, median)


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
        # CI required propagates an upstream failure. It is never evidence
        # for an exception on its own. Inspect any other failing step normally.
        if job["name"] == "CI required" and job["conclusion"] == "failure":
            errors = [(s["name"], s["conclusion"]) for s in job["steps"]
                      if s["conclusion"] not in ("success", "skipped")]
            if errors == [(VERDICT, "failure")]:
                continue
        ok, reason = classify(job, medians)
        allowed &= ok
        details.append(job["name"] + ": " + reason)
    return allowed and bool(details), matches[0] + " " + ("; ".join(details) or "no failure evidence")


def check(repo, pr, head):
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", repo) or pr <= 0 or not re.fullmatch("[0-9a-fA-F]{40}", head):
        raise ValueError("expected owner/repo, positive PR number and full commit SHA")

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
        candidate = candidate or commit(head)
        if same_change(candidate, commit(run["head_sha"])):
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
    if allowed and not current:
        return False, "head does not match the PR: " + reason
    return allowed, reason


def self_test():
    def commit(tree, patch):
        return {"commit": {"tree": {"sha": tree}}, "files": [{"filename": "a", "patch": patch}]}

    def step(name, result="failure"):
        return {"name": name, "conclusion": result}

    def timed(duration):
        return {"started_at": "2026-01-01T00:00:00Z",
                "completed_at": "2026-01-01T00:%02d:%02dZ" % divmod(duration, 60)}

    def job(*steps, result="failure", duration=60):
        return dict(timed(duration), name="lane", conclusion=result, steps=list(steps))

    def slow(duration=180, setup=21, extra=()):
        return job(dict(step("Set up job", "success"), **timed(setup)),
                   step("Run tests", "cancelled"), *extra, result="cancelled", duration=duration)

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
        ("lost runner", [head], [job()], True),
        ("artifact", [head], [job(step("Download artifact"))], True),
        ("unknown verdict", [head], [platform, dict(job(step("Check")), name="CI required")], False),
        ("verdict alone", [head], [verdict], False),
        ("no median", [head], [dict(slow(), name="new lane")], False),
    ]
    for name, history, jobs, expected in cases:
        matches = ["run" for entry in history if same_change(head, entry)]
        actual, why = decide(matches, jobs, {"lane": 118})
        if actual != expected:
            sys.exit("[FAIL] %s: %s" % (name, why))
    print("[PASS] ci-requeue-check: %d cases" % len(cases))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("self-test")
    command = commands.add_parser("check")
    command.add_argument("--repo", required=True)
    command.add_argument("--pr", required=True, type=int)
    command.add_argument("--head", required=True)
    command.add_argument("--json", action="store_true")
    args = parser.parse_args()
    if args.command == "self-test":
        return self_test()
    try:
        allow, reason = check(args.repo, args.pr, args.head)
    except (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError, AttributeError) as exc:
        allow, reason = False, "cannot verify queue history: %s" % exc
    decision = "ALLOW" if allow else "DENY"
    print(json.dumps(dict(decision=decision, reason=reason)) if args.json else decision + ": " + reason)
    return 0 if allow else 1


if __name__ == "__main__":
    sys.exit(main())
