"""Verdict of the `CI required` job of .github/workflows/ci.yml: the one check a
branch ruleset (merge queue) requires, on pull_request and merge_group alike.

  python3 scripts/ci-required.py verdict
      Reads NEEDS (`${{ toJSON(needs) }}`), EVENT (`github.event_name`),
      REF (`github.ref`), MERGE_QUEUE (`vars.PION_MERGE_QUEUE`) and RUN_ATTEMPT (`github.run_attempt`);
      exits 1 with the reasons unless every job ended as the rules below allow.
  python3 scripts/ci-required.py self-test

Rules (fail-closed: anything not explicitly allowed is red):
  * `changes` must have succeeded with `code_changed` exactly "true" or "false".
    A failed, cancelled or skipped `changes`, or a missing / other output, is red:
    it must never turn into "every heavy job skipped, so green".
  * code_changed=false (only scripts/ci-ignored-paths.txt paths changed): every
    other job must be `skipped`.
  * A reuse_run_id is legal only on a queue-enabled main push with code_changed=true.
    Every heavy job must then be skipped, and toolchain-publish must succeed or skip.
  * Otherwise, code_changed=true: every other job must be `success`, except
      - with MERGE_QUEUE=on on pull_request: the macOS lane (`macos`) and the
        cross-host SSA parity job that needs it may be `skipped` (macOS runs in
        the merge queue, or on demand: ci-macos.yml);
      - with MERGE_QUEUE=on on push (main): parity and Linux ARM64 E2E may be
        `skipped` (the merge queue ran them on this very commit; Linux x64 and
        Windows x64 E2E run reduced: cache producers, native run of the
        Zig-cross-compiled executable).
      - `toolchain-publish` (main pushes only, fail-open) may be `skipped` on
        any event; it must never be `failure` or `cancelled`.
    On merge_group nothing else may be skipped.
  * merge_group with RUN_ATTEMPT != 1 is red: a queue run is never re-run to
    green (a re-run cannot put a pull request back into the queue anyway); a
    platform failure is re-queued (new group, new run) with a PR comment.
  * A job this script does not know is red (add it to JOBS below).
"""
import json, os, re, sys

# Every job of ci.yml that `CI required` needs, and when it may be skipped
# with code_changed=true: "pr-queue" (pull_request, MERGE_QUEUE=on),
# "push-queue" (push, MERGE_QUEUE=on).
JOBS = {
    "macos": {"pr-queue"},
    "stage-ssa-cross-host-parity": {"pr-queue", "push-queue"},
    "linux-x86_64-bootstrap": set(),
    "linux-x86_64-e2e": set(),
    "linux-arm64-bootstrap": set(),
    "linux-arm64-e2e": {"push-queue"},
    "windows-x86_64-bootstrap": set(),
    "windows-x86_64-e2e": set(),  # main push in queue mode: runs its cross-compiled-executable check
    "windows-arm64": set(),
    # main pushes only (vars.PION_TOOLCHAIN_PUBLISH != 'off'), skipped everywhere else; its
    # publish steps are continue-on-error, so a failed publish still ends the job `success`.
    "toolchain-publish": {"any"},
}


def verdict(needs, event, merge_queue, run_attempt, ref=""):
    errs = []
    q = merge_queue == "on"
    if event == "merge_group" and str(run_attempt) != "1":
        errs.append("merge_group run attempt %s: queue runs are never re-run; push a fix and re-queue "
                    "(a platform failure: re-queue with a PR comment naming the run and the error)" % run_attempt)
    ch = needs.get("changes")
    if not isinstance(ch, dict) or ch.get("result") != "success":
        errs.append("`changes` did not succeed (%s)" % (ch.get("result") if isinstance(ch, dict) else "missing"))
        return errs
    cc = (ch.get("outputs") or {}).get("code_changed")
    if cc not in ("true", "false"):
        errs.append("`changes` gave code_changed=%r (want exactly 'true' or 'false')" % (cc,))
        return errs
    reuse = ch["outputs"].get("reuse_run_id", "")
    if reuse != "" and not (event == "push" and ref == "refs/heads/main" and q and cc == "true"
                            and isinstance(reuse, str)
                            and re.fullmatch(r"[1-9][0-9]{0,18}", reuse)):
        errs.append("invalid reuse_run_id=%r for %s on %r (merge queue %s, code_changed=%s)" % (reuse, event, ref, merge_queue, cc))
        return errs
    for job, info in sorted(needs.items()):
        if job == "changes":
            continue
        res = info.get("result") if isinstance(info, dict) else None
        if job not in JOBS:
            errs.append("unknown job `%s` (%s): add it to JOBS in scripts/ci-required.py" % (job, res))
            continue
        if cc == "false" or (reuse and job != "toolchain-publish"):
            if res != "skipped":
                why = "reusing queue run " + reuse if reuse else "only ignored paths changed"
                errs.append("`%s` is %s although %s (want skipped)" % (job, res, why))
            continue
        allowed = {"success"}
        if "any" in JOBS[job]:
            allowed.add("skipped")
        if q and event == "pull_request" and "pr-queue" in JOBS[job]:
            allowed.add("skipped")
        if q and event == "push" and "push-queue" in JOBS[job]:
            allowed.add("skipped")
        if res not in allowed:
            errs.append("`%s` is %s (allowed: %s)" % (job, res, "/".join(sorted(allowed))))
    missing = sorted(set(JOBS) - set(needs))
    if missing:
        errs.append("`CI required` does not need: %s" % ", ".join(missing))
    return errs


def wiring_errors(needs, env_vars):
    errs = []
    # The workflow also hands `changes`' result and output explicitly ([required-gate]):
    # they must agree with NEEDS (a gate wired to the wrong job fails here).
    ch = needs.get("changes") if isinstance(needs.get("changes"), dict) else {}
    outputs = ch.get("outputs") or {}
    for env, got in (("CHANGES_RESULT", ch.get("result")), ("CODE_CHANGED", outputs.get("code_changed")),
                     ("REUSE_RUN_ID", outputs.get("reuse_run_id") or None)):
        if env in env_vars and (env_vars[env] or None) != got:
            errs.append("%s=%r disagrees with needs.changes (%r)" % (env, env_vars[env], got))
    return errs


def self_test():
    def needs(cc="true", over=None):
        n = {"changes": {"result": "success", "outputs": {"code_changed": cc}}}
        for j in JOBS:
            n[j] = {"result": "success" if cc == "true" else "skipped", "outputs": {}}
        for j, r in (over or {}).items():
            if r is None:
                n.pop(j, None)
            elif j == "changes":
                n[j] = r
            else:
                n[j] = {"result": r, "outputs": {}}
        return n
    mac_skip = {"macos": "skipped", "stage-ssa-cross-host-parity": "skipped"}
    push_skip = {"stage-ssa-cross-host-parity": "skipped", "linux-arm64-e2e": "skipped"}
    cases = [
        ("all green, PR, queue off", needs(), "pull_request", "", 1, True),
        ("all green, merge_group", needs(), "merge_group", "on", 1, True),
        ("docs only: all skipped", needs("false"), "pull_request", "on", 1, True),
        ("docs only in the queue", needs("false"), "merge_group", "on", 1, True),
        ("macOS skipped on PR, queue on", needs(over=mac_skip), "pull_request", "on", 1, True),
        ("macOS skipped on PR, queue off", needs(over=mac_skip), "pull_request", "", 1, False),
        ("macOS skipped in the queue", needs(over=mac_skip), "merge_group", "on", 1, False),
        ("E2E skipped on main push, queue on", needs(over=push_skip), "push", "on", 1, True),
        ("E2E skipped on main push, queue off", needs(over=push_skip), "push", "", 1, False),
        ("E2E skipped on PR, queue on", needs(over={"windows-x86_64-e2e": "skipped"}), "pull_request", "on", 1, False),
        ("Windows x64 E2E skipped on main push, queue on", needs(over={"windows-x86_64-e2e": "skipped"}), "push", "on", 1, False),
        ("a failure", needs(over={"linux-arm64-e2e": "failure"}), "pull_request", "on", 1, False),
        ("macOS failed in the queue", needs(over={"macos": "failure"}), "merge_group", "on", 1, False),
        ("a cancellation", needs(over={"windows-arm64": "cancelled"}), "merge_group", "on", 1, False),
        ("queue re-run", needs(), "merge_group", "on", 2, False),
        ("PR re-run is not the queue's business", needs(), "pull_request", "on", 2, True),
        ("changes failed, all skipped", needs("false", over={"changes": {"result": "failure", "outputs": {}}}), "pull_request", "on", 1, False),
        ("changes cancelled", needs("false", over={"changes": {"result": "cancelled", "outputs": {}}}), "merge_group", "on", 1, False),
        ("changes skipped", needs("false", over={"changes": {"result": "skipped", "outputs": {}}}), "pull_request", "on", 1, False),
        ("changes output missing", needs("false", over={"changes": {"result": "success", "outputs": {}}}), "pull_request", "on", 1, False),
        ("changes output odd", needs("false", over={"changes": {"result": "success", "outputs": {"code_changed": "False"}}}), "pull_request", "on", 1, False),
        ("changes not needed", needs(over={"changes": None}), "pull_request", "on", 1, False),
        ("docs only but a job ran", needs("false", over={"linux-x86_64-bootstrap": "success"}), "pull_request", "on", 1, False),
        ("docs only but a job failed", needs("false", over={"windows-arm64": "failure"}), "pull_request", "on", 1, False),
        ("a job not needed", needs(over={"linux-arm64-bootstrap": None}), "pull_request", "on", 1, False),
        ("an unknown job", dict(needs(), **{"new-job": {"result": "success"}}), "pull_request", "on", 1, False),
        ("publish skipped on a PR", needs(over={"toolchain-publish": "skipped"}), "pull_request", "on", 1, True),
        ("publish skipped in the queue", needs(over={"toolchain-publish": "skipped"}), "merge_group", "on", 1, True),
        ("publish job failed on main", needs(over={"toolchain-publish": "failure"}), "push", "on", 1, False),
        ("publish job cancelled", needs(over={"toolchain-publish": "cancelled"}), "push", "", 1, False),
    ]
    def reused(run="123", cc="true", over=None):
        n = needs(cc, dict({j: "skipped" for j in JOBS}, **(over or {})))
        n["changes"]["outputs"]["reuse_run_id"] = run
        return n

    normal = needs(over=push_skip)
    normal["changes"]["outputs"]["reuse_run_id"] = ""
    cases.extend([
        ("explicit miss", normal, "push", "on", 1, True),
        ("reuse, publishing off", reused(), "push", "on", 1, True),
        ("reuse, published", reused("9"*19, over={"toolchain-publish": "success"}), "push", "on", 1, True),
        ("reuse, queue off", reused(), "push", "off", 1, False),
        ("reuse, docs only", reused(cc="false"), "push", "on", 1, False),
        ("reuse, missing job", reused(over={"macos": None}), "push", "on", 1, False),
        ("reuse, unknown job", reused(over={"unknown": "skipped"}), "push", "on", 1, False),
    ])
    for ev in ("pull_request", "merge_group", "workflow_dispatch"):
        cases.append(("reuse on " + ev, reused(), ev, "on", 1, False))
    for run in ("", "0", "01", "1 ", "1\n", "1a", "-1", "1"*20, 123, None):
        cases.append(("bad reuse ID %r" % run, reused(run), "push", "on", 1, False))
    for job in JOBS:
        for result in ("success", "failure", "cancelled"):
            if job != "toolchain-publish" or result != "success":
                cases.append(("reuse with " + job + " " + result, reused(over={job: result}), "push", "on", 1, False))
    bad = 0
    for name, n, ev, q, att, want in cases:
        got = not verdict(n, ev, q, att, "refs/heads/main")
        if got != want:
            bad += 1
            print("FAIL: ci-required self-test: %s -> %s, want %s (%s)" % (name, got, want, verdict(n, ev, q, att, "refs/heads/main")))
    for ref in ("", "refs/heads/dev", "refs/tags/main"):
        if not verdict(reused(), "push", "on", 1, ref):
            bad += 1
            print("FAIL: ci-required accepted reuse on ref %r" % ref)
    for n, explicit, want in ((reused(), "123", True), (reused(), "", False), (reused(), "124", False),
                              (normal, "", True), (needs(), "", True), (normal, "123", False)):
        if (not wiring_errors(n, {"REUSE_RUN_ID": explicit})) != want:
            bad += 1
            print("FAIL: ci-required wiring: %s vs %r" % (n["changes"], explicit))
    if bad:
        sys.exit(1)
    print("[PASS] ci-required self-test (%d verdicts, 3 ref guards, 6 wiring cases)" % len(cases))


def main(argv):
    if argv[1:] == ["self-test"]:
        self_test()
        return
    if argv[1:] != ["verdict"]:
        sys.exit(__doc__)
    try:
        needs = json.loads(os.environ["NEEDS"])
    except (KeyError, ValueError) as e:
        sys.exit("FAIL: ci-required: NEEDS is not the JSON of `needs` (%s)" % e)
    if not isinstance(needs, dict):
        sys.exit("FAIL: ci-required: NEEDS is not a mapping")
    ev, q, att = os.environ.get("EVENT", ""), os.environ.get("MERGE_QUEUE", ""), os.environ.get("RUN_ATTEMPT", "")
    for job in sorted(needs):
        info = needs[job] if isinstance(needs[job], dict) else {}
        print("  %-28s %s %s" % (job, info.get("result"), json.dumps(info.get("outputs") or {})))
    errs = verdict(needs, ev, q, att, os.environ.get("REF", ""))
    errs.extend(wiring_errors(needs, os.environ))
    for e in errs:
        print("::error title=CI required::%s" % e)
    if errs:
        sys.exit(1)
    print("[PASS] CI required (%s, merge queue %s, attempt %s)" % (ev, q or "off", att))


if __name__ == "__main__":
    main(sys.argv)
