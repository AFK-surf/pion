#!/usr/bin/env python3
"""The newest `main` commit with a published toolchain for one platform.

    python3 scripts/ci-published-rev.py --platform <p> [--limit N]

Not every `main` commit gets a package (a push of ignored paths only starts no
`ci` run; a merge-queue batch publishes its last commit), so a daily job that
tests with the published toolchain checks out the newest of the last N (30)
`main` commits that has one (`setup-pion-ci.py status`), tests and toolchain
from the same commit. Prints and writes to $GITHUB_OUTPUT `rev` (empty: none
in range, or the query could not tell: `note` then starts with "no answer") and `behind` (how many newer commits were passed over),
and a line to $GITHUB_STEP_SUMMARY.
"""
import json, os, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STATUS = os.path.join(ROOT, ".github", "actions", "setup-pion", "setup-pion-ci.py")


def pick(rows, platform):
    """rows: setup-pion-ci.py status rows, newest first. (rev, behind) or ("", None)."""
    for i, r in enumerate(rows):
        if r.get("platforms", {}).get(platform) is True:
            return r["rev"], i
    return "", None


def main(argv):
    args = dict(zip(argv[1::2], argv[2::2]))
    platform = args.get("--platform") or sys.exit(__doc__)
    limit = args.get("--limit", "30")
    r = subprocess.run([sys.executable, STATUS, "status", "--limit", limit, "--json"], capture_output=True, text=True)
    try:
        st = json.loads(r.stdout)
    except ValueError:
        st = {"ok": False, "error": (r.stderr or r.stdout).strip()[-200:]}
    rows = st.get("rows", []) if st.get("ok") else []
    rev, behind = pick(rows, platform)
    if rev:
        note = "%s toolchain of %s, %d commit(s) behind the head of main" % (platform, rev[:12], behind)
    elif st.get("ok") and rows and all(r.get("platforms", {}).get(platform) is False for r in rows):
        note = "no %s toolchain on the newest %d main commits" % (platform, len(rows))
    elif st.get("ok"):
        unknown = sum(1 for r in rows if r.get("platforms", {}).get(platform) is not False)
        note = "no answer for %d of the newest %d main commits (none of the others has a %s toolchain)" % (unknown, len(rows), platform)
    else:
        note = "no answer from setup-pion-ci.py status (%s)" % " ".join(str(st.get("error")).split())[-160:]
    print("rev=%s\nbehind=%s\nnote=%s" % (rev, "" if behind is None else behind, note))
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as f:
            f.write("rev=%s\nbehind=%s\nnote=%s\n" % (rev, "" if behind is None else behind, note))
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write("- %s\n" % note)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
