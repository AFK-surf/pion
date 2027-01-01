"""Verdict of the `CI required` job of .github/workflows/ci.yml: the one check a
branch ruleset (merge queue) requires, on pull_request and merge_group alike.

  python3 scripts/ci-required.py verdict
      Reads NEEDS (`${{ toJSON(needs) }}`), EVENT (`github.event_name`),
      REF (`github.ref`), MERGE_QUEUE (`vars.PION_MERGE_QUEUE`),
      TOOLCHAIN_PUBLISH (`vars.PION_TOOLCHAIN_PUBLISH`) and RUN_ATTEMPT (`github.run_attempt`);
      exits 1 with the reasons unless every job ended as the rules below allow.
  python3 scripts/ci-required.py self-test

Rules (fail-closed: anything not explicitly allowed is red):
  * `changes` must have succeeded with `code_changed` exactly "true" or "false".
    A failed, cancelled or skipped `changes`, or a missing / other output, is red:
    it must never turn into "every heavy job skipped, so green".
  * code_changed=false (only scripts/ci-ignored-paths.txt paths changed): every
    other job must be `skipped`.
  * A reuse_run_id is legal only on a queue-enabled main push with code_changed=true.
    Linux ARM64 E2E must then be `skipped`. Each cache group listed in
    `reuse_miss_caches` (sorted, unique comma-separated names) requires its exact
    producer jobs (and `cross-win` consumers when `arm64-prep` is cold) to succeed;
    each bootstrap job must also succeed when publishing is on and its `reuse_art_<plat>`
    is empty. Every other job must be `skipped`; toolchain-publish must be `skipped`
    when publishing is off, else `success` or `skipped`.
  * Otherwise, code_changed=true: every other job must be `success`, except
      - with MERGE_QUEUE=on on pull_request: the macOS lane (`macos`) may be
        `skipped` (macOS runs in the merge queue, or on demand: ci-macos.yml);
        the three Windows jobs may be `skipped` only when `win_sensitive == "false"`,
        and the two Linux ARM64 jobs may be `skipped` only when
        `arm64_sensitive == "false"`;
      - with MERGE_QUEUE=on on push (main): Linux ARM64 E2E may be
        `skipped` (the merge queue ran it on this very commit; Linux x64 and
        Windows x64 E2E run reduced: cache producers, native run of the
        Zig-cross-compiled executable).
      - `toolchain-publish` (main pushes only, fail-open) may be `skipped` on
        any event; it must never be `failure` or `cancelled`.
    When both `linux-x86_64-bootstrap` and `macos` succeeded (code_changed=true,
    no reuse_run_id), their `stage-ssa-sha256` outputs must both match
    `^[0-9a-f]{64}$` and be equal (fail-closed cross-host fixed-point SSA parity).
    On merge_group nothing else may be skipped.
  * merge_group with RUN_ATTEMPT != 1 is red: a queue run is never re-run to
    green (a re-run cannot put a pull request back into the queue anyway); a
    platform failure is re-queued (new group, new run) with a PR comment.
  * A job this script does not know is red (add it to JOBS below).
"""
import json, os, re, sys

# Every job of ci.yml that `CI required` needs, and when it may be skipped
# with code_changed=true: "pr-queue" (pull_request, MERGE_QUEUE=on),
# "pr-win-defer" (pull_request, MERGE_QUEUE=on, win_sensitive == "false"),
# "pr-arm64-defer" (pull_request, MERGE_QUEUE=on, arm64_sensitive == "false"),
# "push-queue" (push, MERGE_QUEUE=on).
JOBS = {
    "macos": {"pr-queue"},
    "linux-x86_64-bootstrap": set(),
    "linux-x86_64-e2e": set(),
    "linux-arm64-bootstrap": {"pr-arm64-defer"},
    "linux-arm64-e2e": {"push-queue", "pr-arm64-defer"},
    "windows-x86_64-bootstrap": {"pr-win-defer"},
    "windows-x86_64-e2e": {"pr-win-defer"},  # main push in queue mode: runs its cross-compiled-executable check
    "windows-arm64": {"pr-win-defer"},
    # main pushes only (vars.PION_TOOLCHAIN_PUBLISH != 'off'), skipped everywhere else; its
    # publish steps are continue-on-error, so a failed publish still ends the job `success`.
    "toolchain-publish": {"any"},
}

BOOTSTRAP_REUSE_ART = {
    "macos": "reuse_art_darwin_arm64",
    "linux-x86_64-bootstrap": "reuse_art_linux_x86_64",
    "linux-arm64-bootstrap": "reuse_art_linux_arm64",
    "windows-x86_64-bootstrap": "reuse_art_windows_x86_64",
    "windows-arm64": "reuse_art_windows_arm64",
}

CACHE_GROUP_JOBS = {
    "x64-e2e": ("linux-x86_64-bootstrap", "linux-x86_64-e2e"),
    "wasmi": ("linux-x86_64-bootstrap", "linux-x86_64-e2e"),
    # When arm64-prep is cold, merge_group skipped cross-win; main rebuilds it
    # on linux-arm64-bootstrap and runs the native Windows checks on both arches.
    "arm64-prep": ("linux-arm64-bootstrap", "windows-x86_64-bootstrap", "windows-x86_64-e2e", "windows-arm64"),
    "msys2-ucrt64": ("windows-x86_64-bootstrap",),
    "msys2-clangarm64": ("windows-arm64",),
    "qbe-darwin-arm64": ("macos",),
    "qbe-windows-x86_64": ("windows-x86_64-bootstrap",),
    "qbe-windows-arm64": ("windows-arm64",),
    "qbe-san-linux-x86_64": ("linux-x86_64-bootstrap",),
    "qbe-san-linux-arm64": ("linux-arm64-bootstrap",),
}

ID_RE = re.compile(r"[1-9][0-9]{0,18}")
SSA_SHA256_RE = re.compile(r"[0-9a-f]{64}", re.ASCII)


def ssa_parity_errors(needs):
    """Fail-closed cross-host fixed-point SSA SHA-256 parity check when both
    linux-x86_64-bootstrap and macos succeeded."""
    linux = needs.get("linux-x86_64-bootstrap")
    macos = needs.get("macos")
    if not (isinstance(linux, dict) and linux.get("result") == "success"
            and isinstance(macos, dict) and macos.get("result") == "success"):
        return []
    linux_out = linux.get("outputs") if isinstance(linux.get("outputs"), dict) else {}
    macos_out = macos.get("outputs") if isinstance(macos.get("outputs"), dict) else {}
    linux_sha = linux_out.get("stage-ssa-sha256")
    macos_sha = macos_out.get("stage-ssa-sha256")
    errs = []
    if not (isinstance(linux_sha, str) and SSA_SHA256_RE.fullmatch(linux_sha)):
        errs.append("cross-host SSA parity: linux-x86_64-bootstrap invalid or missing stage-ssa-sha256=%r" % (linux_sha,))
    if not (isinstance(macos_sha, str) and SSA_SHA256_RE.fullmatch(macos_sha)):
        errs.append("cross-host SSA parity: macos invalid or missing stage-ssa-sha256=%r" % (macos_sha,))
    if not errs and linux_sha != macos_sha:
        errs.append("cross-host SSA parity mismatch: linux-x86_64-bootstrap=%s != macos=%s" % (linux_sha, macos_sha))
    return errs


def parse_miss_caches(raw, reuse):
    if raw == "":
        return set(), None
    if not reuse:
        return set(), "unexpected reuse_miss_caches=%r without reuse_run_id" % (raw,)
    if not isinstance(raw, str):
        return set(), "invalid reuse_miss_caches=%r (want string)" % (raw,)
    parts = raw.split(",")
    if any(p not in CACHE_GROUP_JOBS for p in parts):
        return set(), "invalid reuse_miss_caches=%r (unknown or empty cache group)" % (raw,)
    if len(set(parts)) != len(parts) or ",".join(sorted(parts)) != raw:
        return set(), "invalid reuse_miss_caches=%r (must be sorted unique names)" % (raw,)
    return set(parts), None


def verdict(needs, event, merge_queue, run_attempt, ref="", toolchain_publish=""):
    errs = []
    q = merge_queue == "on"
    publish_off = str(toolchain_publish or "").strip().lower() == "off"
    if event == "merge_group" and str(run_attempt) != "1":
        errs.append("merge_group run attempt %s: queue runs are never re-run; push a fix and re-queue "
                    "(a platform failure: re-queue with a PR comment naming the run and the error)" % run_attempt)
    ch = needs.get("changes")
    if not isinstance(ch, dict) or ch.get("result") != "success":
        errs.append("`changes` did not succeed (%s)" % (ch.get("result") if isinstance(ch, dict) else "missing"))
        return errs
    outputs = ch.get("outputs") or {}
    cc = outputs.get("code_changed")
    if cc not in ("true", "false"):
        errs.append("`changes` gave code_changed=%r (want exactly 'true' or 'false')" % (cc,))
        return errs
    reuse = outputs.get("reuse_run_id", "")
    miss_caches, miss_err = parse_miss_caches(outputs.get("reuse_miss_caches", ""), reuse != "")
    if miss_err:
        errs.append(miss_err)
        return errs
    if reuse != "":
        if not (event == "push" and ref == "refs/heads/main" and q and cc == "true"
                and isinstance(reuse, str) and ID_RE.fullmatch(reuse)):
            errs.append("invalid reuse_run_id=%r for %s on %r (merge queue %s, code_changed=%s)" % (reuse, event, ref, merge_queue, cc))
            return errs
        for art_key in sorted(BOOTSTRAP_REUSE_ART.values()):
            art_id = outputs.get(art_key, "")
            if art_id != "":
                if publish_off:
                    errs.append("unexpected %s=%r when PION_TOOLCHAIN_PUBLISH=off" % (art_key, art_id))
                elif not (isinstance(art_id, str) and ID_RE.fullmatch(art_id)):
                    errs.append("invalid %s=%r for reuse_run_id=%s" % (art_key, art_id, reuse))
        if errs:
            return errs
    reuse_need = set()
    if reuse:
        for group in miss_caches:
            reuse_need.update(CACHE_GROUP_JOBS[group])
        if not publish_off:
            for jname, art_key in BOOTSTRAP_REUSE_ART.items():
                if outputs.get(art_key, "") == "":
                    reuse_need.add(jname)
    win_defer = q and event == "pull_request" and outputs.get("win_sensitive") == "false"
    arm64_defer = q and event == "pull_request" and outputs.get("arm64_sensitive") == "false"
    for job, info in sorted(needs.items()):
        if job == "changes":
            continue
        res = info.get("result") if isinstance(info, dict) else None
        if job not in JOBS:
            errs.append("unknown job `%s` (%s): add it to JOBS in scripts/ci-required.py" % (job, res))
            continue
        if cc == "false":
            if res != "skipped":
                errs.append("`%s` is %s although only ignored paths changed (want skipped)" % (job, res))
            continue
        if reuse:
            if job == "toolchain-publish":
                allowed = {"skipped"} if publish_off else {"success", "skipped"}
                if res not in allowed:
                    errs.append("`%s` is %s (allowed: %s)" % (job, res, "/".join(sorted(allowed))))
            elif job in reuse_need:
                if res != "success":
                    errs.append("`%s` is %s although needed for missing cache/artifact on reuse run %s (want success)" % (job, res, reuse))
            else:
                if res != "skipped":
                    errs.append("`%s` is %s although reusing queue run %s (want skipped)" % (job, res, reuse))
            continue
        allowed = {"success"}
        if "any" in JOBS[job]:
            allowed.add("skipped")
        if q and event == "pull_request" and "pr-queue" in JOBS[job]:
            allowed.add("skipped")
        if q and event == "push" and "push-queue" in JOBS[job]:
            allowed.add("skipped")
        if win_defer and "pr-win-defer" in JOBS[job]:
            allowed.add("skipped")
        if arm64_defer and "pr-arm64-defer" in JOBS[job]:
            allowed.add("skipped")
        if res not in allowed:
            errs.append("`%s` is %s (allowed: %s)" % (job, res, "/".join(sorted(allowed))))
    missing = sorted(set(JOBS) - set(needs))
    if missing:
        errs.append("`CI required` does not need: %s" % ", ".join(missing))
    if cc == "true" and not reuse:
        errs.extend(ssa_parity_errors(needs))
    return errs


def wiring_errors(needs, env_vars):
    errs = []
    # The workflow also hands `changes`' result and output explicitly ([required-gate]):
    # they must agree with NEEDS (a gate wired to the wrong job fails here).
    ch = needs.get("changes") if isinstance(needs.get("changes"), dict) else {}
    outputs = ch.get("outputs") or {}
    for env, got in (("CHANGES_RESULT", ch.get("result")), ("CODE_CHANGED", outputs.get("code_changed")),
                     ("REUSE_RUN_ID", outputs.get("reuse_run_id") or None),
                     ("REUSE_MISS_CACHES", outputs.get("reuse_miss_caches") or None)):
        if env in env_vars and (env_vars[env] or None) != got:
            errs.append("%s=%r disagrees with needs.changes (%r)" % (env, env_vars[env], got))
    for env, job in (("LINUX_SSA_SHA256", "linux-x86_64-bootstrap"), ("MACOS_SSA_SHA256", "macos")):
        info = needs.get(job) if isinstance(needs.get(job), dict) else {}
        jout = info.get("outputs") if isinstance(info.get("outputs"), dict) else {}
        got = jout.get("stage-ssa-sha256") or None
        if env in env_vars and (env_vars[env] or None) != got:
            errs.append("%s=%r disagrees with needs.%s.outputs.stage-ssa-sha256 (%r)" % (env, env_vars[env], job, got))
    return errs


def self_test():
    ssa_a = "0123456789abcdef" * 4
    ssa_b = "fedcba9876543210" * 4

    def needs(cc="true", over=None):
        n = {"changes": {"result": "success", "outputs": {"code_changed": cc}}}
        for j in JOBS:
            out = {"stage-ssa-sha256": ssa_a} if cc == "true" and j in ("macos", "linux-x86_64-bootstrap") else {}
            n[j] = {"result": "success" if cc == "true" else "skipped", "outputs": out}
        for j, r in (over or {}).items():
            if r is None:
                n.pop(j, None)
            elif j == "changes" or isinstance(r, dict):
                n[j] = r
            else:
                n[j] = {"result": r, "outputs": {}}
        return n
    mac_skip = {"macos": "skipped"}
    push_skip = {"linux-arm64-e2e": "skipped"}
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
    def reused(run="123", cc="true", over=None, arts="all"):
        n = needs(cc, dict({j: "skipped" for j in JOBS}, **(over or {})))
        n["changes"]["outputs"]["reuse_run_id"] = run
        if arts == "all":
            for i, k in enumerate(sorted(BOOTSTRAP_REUSE_ART.values()), 1):
                n["changes"]["outputs"][k] = str(100 + i)
        elif isinstance(arts, dict):
            n["changes"]["outputs"].update(arts)
        return n

    normal = needs(over=push_skip)
    normal["changes"]["outputs"]["reuse_run_id"] = ""
    cases.extend([
        ("explicit miss", normal, "push", "on", 1, True),
        ("reuse, full arts", reused(), "push", "on", 1, True),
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

    # Per-group cache miss reuse on push: main
    for group, want_jobs in sorted(CACHE_GROUP_JOBS.items()):
        ok_over = {j: "success" for j in want_jobs}
        ok_over["toolchain-publish"] = "success"
        c = reused(over=ok_over)
        c["changes"]["outputs"]["reuse_miss_caches"] = group
        cases.append(("cache miss %s: exact jobs ran" % group, c, "push", "on", 1, True))
        for j in want_jobs:
            c_skip = reused(over={k: "success" for k in want_jobs if k != j})
            c_skip["changes"]["outputs"]["reuse_miss_caches"] = group
            cases.append(("cache miss %s: %s skipped -> red" % (group, j), c_skip, "push", "on", 1, False))
        extra = "macos" if "macos" not in want_jobs else "linux-arm64-e2e"
        c_extra = reused(over=dict(ok_over, **{extra: "success"}))
        c_extra["changes"]["outputs"]["reuse_miss_caches"] = group
        cases.append(("cache miss %s: extra %s ran -> red" % (group, extra), c_extra, "push", "on", 1, False))
    both_x64 = reused(over={"linux-x86_64-bootstrap": "success", "linux-x86_64-e2e": "success"})
    both_x64["changes"]["outputs"]["reuse_miss_caches"] = "wasmi,x64-e2e"
    cases.append(("cache miss wasmi,x64-e2e", both_x64, "push", "on", 1, True))
    for bad_miss in ("unknown", "x64-e2e,x64-e2e", "x64-e2e,wasmi", "x64-e2e,", " x64-e2e", ["x64-e2e"]):
        cm = reused()
        cm["changes"]["outputs"]["reuse_miss_caches"] = bad_miss
        cases.append(("bad reuse_miss_caches %r" % (bad_miss,), cm, "push", "on", 1, False))
    no_reuse_miss = needs(over=push_skip)
    no_reuse_miss["changes"]["outputs"]["reuse_miss_caches"] = "x64-e2e"
    cases.append(("reuse_miss_caches without reuse_run_id", no_reuse_miss, "push", "on", 1, False))

    # Partial per-platform reuse on push: main
    partial_arts = {k: str(200 + i) for i, k in enumerate(sorted(BOOTSTRAP_REUSE_ART.values()), 1)}
    partial_arts["reuse_art_windows_arm64"] = ""
    cases.extend([
        ("partial reuse: missing win-arm64 ran", reused(arts=partial_arts, over={"windows-arm64": "success", "toolchain-publish": "success"}), "push", "on", 1, True),
        ("partial reuse: missing win-arm64 skipped", reused(arts=partial_arts, over={"windows-arm64": "skipped"}), "push", "on", 1, False),
        ("partial reuse: missing win-arm64 failed", reused(arts=partial_arts, over={"windows-arm64": "failure"}), "push", "on", 1, False),
        ("partial reuse: 0 arts all 5 bootstraps ran", reused(arts={}, over={j: "success" for j in BOOTSTRAP_REUSE_ART}), "push", "on", 1, True),
        ("partial reuse: 0 arts but macos skipped", reused(arts={}, over={j: "success" for j in BOOTSTRAP_REUSE_ART if j != "macos"}), "push", "on", 1, False),
        ("partial reuse: bad art id", reused(arts=dict(partial_arts, reuse_art_darwin_arm64="0")), "push", "on", 1, False),
        ("partial reuse: non-numeric art id", reused(arts=dict(partial_arts, reuse_art_darwin_arm64="abc")), "push", "on", 1, False),
    ])

    # PR deferral of Windows 3 + Linux ARM64 2 when PION_MERGE_QUEUE=on
    def pr_needs(win_s=None, arm64_s=None, over=None):
        n = needs(over=over)
        if win_s is not None:
            n["changes"]["outputs"]["win_sensitive"] = win_s
        if arm64_s is not None:
            n["changes"]["outputs"]["arm64_sensitive"] = arm64_s
        return n

    win_jobs = {"windows-x86_64-bootstrap": "skipped", "windows-x86_64-e2e": "skipped", "windows-arm64": "skipped"}
    arm64_jobs = {"linux-arm64-bootstrap": "skipped", "linux-arm64-e2e": "skipped"}
    cases.extend([
        ("PR defer both win & arm64", pr_needs("false", "false", dict(mac_skip, **win_jobs, **arm64_jobs)), "pull_request", "on", 1, True),
        ("PR win_sensitive=true, arm64 deferred", pr_needs("true", "false", dict(mac_skip, **arm64_jobs)), "pull_request", "on", 1, True),
        ("PR ARM deferred, Windows x64 E2E missing", pr_needs("true", "false", {**mac_skip, **arm64_jobs, "windows-x86_64-e2e": "skipped"}), "pull_request", "on", 1, False),
        ("PR ARM deferred, Windows ARM missing", pr_needs("true", "false", {**mac_skip, **arm64_jobs, "windows-arm64": "skipped"}), "pull_request", "on", 1, False),
        ("PR ARM deferred, bootstrap failed", pr_needs("true", "false", {**mac_skip, **arm64_jobs, "linux-arm64-bootstrap": "failure"}), "pull_request", "on", 1, False),
        ("PR win_sensitive=true, win skipped -> red", pr_needs("true", "false", dict(mac_skip, **win_jobs, **arm64_jobs)), "pull_request", "on", 1, False),
        ("PR arm64_sensitive=true, win deferred", pr_needs("false", "true", dict(mac_skip, **win_jobs)), "pull_request", "on", 1, True),
        ("PR arm64_sensitive=true, arm64 skipped -> red", pr_needs("false", "true", dict(mac_skip, **win_jobs, **arm64_jobs)), "pull_request", "on", 1, False),
        ("PR old base (outputs absent), win skipped -> red", pr_needs(None, None, dict(mac_skip, **win_jobs)), "pull_request", "on", 1, False),
        ("PR old base (outputs absent), arm64 skipped -> red", pr_needs(None, None, dict(mac_skip, **arm64_jobs)), "pull_request", "on", 1, False),
        ("PR queue off, defer flags ignored -> red", pr_needs("false", "false", dict(win_jobs)), "pull_request", "", 1, False),
        ("merge_group ignores defer flags (win) -> red", pr_needs("false", "false", dict(win_jobs)), "merge_group", "on", 1, False),
        ("merge_group ignores defer flags (arm64) -> red", pr_needs("false", "false", dict(arm64_jobs)), "merge_group", "on", 1, False),
    ])

    # Cross-host fixed-point SSA SHA-256 parity (fail-closed)
    cases.extend([
        ("SSA parity match on merge_group", needs(), "merge_group", "on", 1, True),
        ("SSA parity match on PR queue off", needs(), "pull_request", "", 1, True),
        ("SSA parity match on push queue on (no reuse)", needs(over=push_skip), "push", "on", 1, True),
        ("SSA parity mismatch -> red", needs(over={"macos": {"result": "success", "outputs": {"stage-ssa-sha256": ssa_b}}}), "merge_group", "on", 1, False),
        ("SSA parity linux outputs missing -> red", needs(over={"linux-x86_64-bootstrap": {"result": "success", "outputs": {}}}), "merge_group", "on", 1, False),
        ("SSA parity macos outputs missing -> red", needs(over={"macos": {"result": "success", "outputs": {}}}), "merge_group", "on", 1, False),
        ("SSA parity both outputs missing -> red", needs(over={"linux-x86_64-bootstrap": {"result": "success", "outputs": {}}, "macos": {"result": "success", "outputs": {}}}), "merge_group", "on", 1, False),
        ("SSA parity linux outputs null -> red", needs(over={"linux-x86_64-bootstrap": {"result": "success", "outputs": None}}), "merge_group", "on", 1, False),
        ("SSA parity macos outputs null -> red", needs(over={"macos": {"result": "success", "outputs": None}}), "merge_group", "on", 1, False),
        ("SSA parity PR macOS skipped with missing linux sha -> pass", needs(over={"macos": "skipped", "linux-x86_64-bootstrap": {"result": "success", "outputs": {}}}), "pull_request", "on", 1, True),
        ("SSA parity code_changed=false skipped -> pass", needs("false"), "merge_group", "on", 1, True),
        ("SSA parity skipped on reuse_run_id partial rerun", reused(arts={}, over={j: "success" for j in BOOTSTRAP_REUSE_ART}), "push", "on", 1, True),
    ])
    for label, bad_sha in (
        ("empty", ""),
        ("uppercase", ssa_a.upper()),
        ("short-63", ssa_a[:-1]),
        ("long-65", ssa_a + "0"),
        ("non-hex", "g" + ssa_a[1:]),
        ("trailing-newline", ssa_a + "\n"),
        ("whitespace", ssa_a + " "),
        ("int", 123),
        ("none", None),
        ("bool", True),
        ("list", [ssa_a]),
    ):
        cases.append(("SSA parity bad linux %s -> red" % label, needs(over={"linux-x86_64-bootstrap": {"result": "success", "outputs": {"stage-ssa-sha256": bad_sha}}}), "merge_group", "on", 1, False))
        cases.append(("SSA parity bad macos %s -> red" % label, needs(over={"macos": {"result": "success", "outputs": {"stage-ssa-sha256": bad_sha}}}), "merge_group", "on", 1, False))

    bad = 0
    for name, n, ev, q, att, want in cases:
        got = not verdict(n, ev, q, att, "refs/heads/main")
        if got != want:
            bad += 1
            print("FAIL: ci-required self-test: %s -> %s, want %s (%s)" % (name, got, want, verdict(n, ev, q, att, "refs/heads/main")))
    # Publishing-off reuse cases
    off_x64 = reused(arts={}, over={"linux-x86_64-bootstrap": "success", "linux-x86_64-e2e": "success"})
    off_x64["changes"]["outputs"]["reuse_miss_caches"] = "x64-e2e"
    off_arm = reused(arts={}, over={j: "success" for j in CACHE_GROUP_JOBS["arm64-prep"]})
    off_arm["changes"]["outputs"]["reuse_miss_caches"] = "arm64-prep"
    off_arm_skip = reused(arts={}, over={"linux-arm64-bootstrap": "success"})
    off_arm_skip["changes"]["outputs"]["reuse_miss_caches"] = "arm64-prep"
    off_qbe = reused(arts={}, over={"macos": "success"})
    off_qbe["changes"]["outputs"]["reuse_miss_caches"] = "qbe-darwin-arm64"
    off_qbe_skip = reused(arts={})
    off_qbe_skip["changes"]["outputs"]["reuse_miss_caches"] = "qbe-darwin-arm64"
    off_qbe_extra = reused(arts={}, over={"macos": "success", "linux-arm64-e2e": "success"})
    off_qbe_extra["changes"]["outputs"]["reuse_miss_caches"] = "qbe-darwin-arm64"
    off_qbe_win = reused(arts={}, over={"windows-x86_64-bootstrap": "success"})
    off_qbe_win["changes"]["outputs"]["reuse_miss_caches"] = "qbe-windows-x86_64"
    off_qbe_win_skip = reused(arts={})
    off_qbe_win_skip["changes"]["outputs"]["reuse_miss_caches"] = "qbe-windows-x86_64"
    off_qbe_win_extra = reused(arts={}, over={"windows-x86_64-bootstrap": "success", "windows-x86_64-e2e": "success"})
    off_qbe_win_extra["changes"]["outputs"]["reuse_miss_caches"] = "qbe-windows-x86_64"
    off_qbe_win_arm64 = reused(arts={}, over={"windows-arm64": "success"})
    off_qbe_win_arm64["changes"]["outputs"]["reuse_miss_caches"] = "qbe-windows-arm64"
    off_qbe_win_arm64_skip = reused(arts={})
    off_qbe_win_arm64_skip["changes"]["outputs"]["reuse_miss_caches"] = "qbe-windows-arm64"
    off_qbe_win_arm64_extra = reused(arts={}, over={"windows-arm64": "success", "windows-x86_64-bootstrap": "success"})
    off_qbe_win_arm64_extra["changes"]["outputs"]["reuse_miss_caches"] = "qbe-windows-arm64"
    off_san = {}
    for arch in ("x86_64", "arm64"):
        for kind, ran in (("run", (arch,)), ("skip", ()), ("extra", ("x86_64", "arm64"))):
            c = reused(arts={}, over={"linux-%s-bootstrap" % a: "success" for a in ran})
            c["changes"]["outputs"]["reuse_miss_caches"] = "qbe-san-linux-" + arch
            off_san[arch, kind] = c
    pub_off_cases = [
        ("reuse, publishing off, all skipped", reused(arts={}), True),
        ("reuse, publishing off, unexpected art id", reused(arts={"reuse_art_darwin_arm64": "101"}), False),
        ("reuse, publishing off, bootstrap ran", reused(arts={}, over={"macos": "success"}), False),
        ("reuse, publishing off, publish ran", reused(arts={}, over={"toolchain-publish": "success"}), False),
        ("reuse, publishing off, x64-e2e miss runs only x64", off_x64, True),
        ("reuse, publishing off, arm64-prep miss runs arm64-prep group", off_arm, True),
        ("reuse, publishing off, arm64-prep miss skipping win -> red", off_arm_skip, False),
        ("reuse, publishing off, qbe-darwin-arm64 miss runs macos", off_qbe, True),
        ("reuse, publishing off, qbe-darwin-arm64 miss skipping macos -> red", off_qbe_skip, False),
        ("reuse, publishing off, qbe-darwin-arm64 miss extra job -> red", off_qbe_extra, False),
        ("reuse, publishing off, qbe-windows-x86_64 miss runs windows-x86_64-bootstrap", off_qbe_win, True),
        ("reuse, publishing off, qbe-windows-x86_64 miss skipping bootstrap -> red", off_qbe_win_skip, False),
        ("reuse, publishing off, qbe-windows-x86_64 miss extra e2e -> red", off_qbe_win_extra, False),
        ("reuse, publishing off, qbe-windows-arm64 miss runs windows-arm64", off_qbe_win_arm64, True),
        ("reuse, publishing off, qbe-windows-arm64 miss skipping windows-arm64 -> red", off_qbe_win_arm64_skip, False),
        ("reuse, publishing off, qbe-windows-arm64 miss extra job -> red", off_qbe_win_arm64_extra, False),
    ] + [
        ("reuse, publishing off, qbe-san-linux-%s miss: %s" % (arch, kind), c, kind == "run")
        for (arch, kind), c in off_san.items()
    ]
    import importlib.util
    tc_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ci-toolchain.py")
    tc_spec = importlib.util.spec_from_file_location("ci_toolchain", tc_path)
    tc_mod = importlib.util.module_from_spec(tc_spec)
    tc_spec.loader.exec_module(tc_mod)
    if set(CACHE_GROUP_JOBS) != set(tc_mod.MAIN_CACHE_GROUPS):
        bad += 1
        print("FAIL: ci-required CACHE_GROUP_JOBS %r != ci-toolchain.MAIN_CACHE_GROUPS %r" % (
            sorted(CACHE_GROUP_JOBS), sorted(tc_mod.MAIN_CACHE_GROUPS)))
    for name, n, want in pub_off_cases:
        got = not verdict(n, "push", "on", 1, "refs/heads/main", "off")
        if got != want:
            bad += 1
            print("FAIL: ci-required self-test: %s -> %s, want %s (%s)" % (name, got, want, verdict(n, "push", "on", 1, "refs/heads/main", "off")))
    for ref in ("", "refs/heads/dev", "refs/tags/main"):
        if not verdict(reused(), "push", "on", 1, ref):
            bad += 1
            print("FAIL: ci-required accepted reuse on ref %r" % ref)
    wiring_cases = (
        ((reused(), "123", True), (reused(), "", False), (reused(), "124", False),
         (normal, "", True), (needs(), "", True), (normal, "123", False))
    )
    for n, explicit, want in wiring_cases:
        if (not wiring_errors(n, {"REUSE_RUN_ID": explicit})) != want:
            bad += 1
            print("FAIL: ci-required wiring: %s vs %r" % (n["changes"], explicit))
    miss_wiring_cases = (
        (both_x64, "wasmi,x64-e2e", True), (both_x64, "", False), (both_x64, "x64-e2e", False),
        (reused(), "", True), (reused(), "x64-e2e", False),
    )
    for n, explicit, want in miss_wiring_cases:
        if (not wiring_errors(n, {"REUSE_MISS_CACHES": explicit})) != want:
            bad += 1
            print("FAIL: ci-required miss wiring: %s vs %r" % (n["changes"], explicit))
    if bad:
        sys.exit(1)
    mac_fail_errs = verdict(needs(over={"macos": "failure"}), "merge_group", "on", 1, "refs/heads/main")
    if not mac_fail_errs or any("cross-host SSA parity" in e for e in mac_fail_errs):
        print("FAIL: ci-required emitted spurious SSA parity error on macOS failure: %r" % (mac_fail_errs,))
        sys.exit(1)
    ssa_wiring_cases = (
        (needs(), {"LINUX_SSA_SHA256": ssa_a, "MACOS_SSA_SHA256": ssa_a}, True),
        (needs(), {}, True),
        (needs(), {"LINUX_SSA_SHA256": "", "MACOS_SSA_SHA256": ssa_a}, False),
        (needs(), {"LINUX_SSA_SHA256": ssa_a, "MACOS_SSA_SHA256": ssa_b}, False),
        (needs(over={"macos": "skipped"}), {"LINUX_SSA_SHA256": ssa_a, "MACOS_SSA_SHA256": ""}, True),
        (needs(over={"macos": "skipped"}), {"LINUX_SSA_SHA256": ssa_a, "MACOS_SSA_SHA256": ssa_a}, False),
        (needs(over={"linux-x86_64-bootstrap": {"result": "success", "outputs": {}}}), {"LINUX_SSA_SHA256": ""}, True),
    )
    for n, env_map, want in ssa_wiring_cases:
        if (not wiring_errors(n, env_map)) != want:
            bad += 1
            print("FAIL: ci-required SSA wiring: %s vs %r (%s)" % (n, env_map, wiring_errors(n, env_map)))
    if bad:
        sys.exit(1)
    print("[PASS] ci-required self-test (%d verdicts, %d publish-off, 3 ref guards, %d wiring cases)" % (
        len(cases), len(pub_off_cases), len(wiring_cases) + len(miss_wiring_cases) + len(ssa_wiring_cases)))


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
    errs = verdict(needs, ev, q, att, os.environ.get("REF", ""), os.environ.get("TOOLCHAIN_PUBLISH", ""))
    errs.extend(wiring_errors(needs, os.environ))
    for e in errs:
        print("::error title=CI required::%s" % e)
    if errs:
        sys.exit(1)
    print("[PASS] CI required (%s, merge queue %s, attempt %s)" % (ev, q or "off", att))


if __name__ == "__main__":
    main(sys.argv)
