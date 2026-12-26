#!/usr/bin/env python3
"""Markdown for $GITHUB_STEP_SUMMARY from the log of a failed test run, so the
failure reads the next day without re-running anything.

    python3 scripts/ci-failure-summary.py <title> <log> >> "$GITHUB_STEP_SUMMARY"

Lists every `[FAIL] <name> ...` block run-e2e-parallel.sh printed, each with the
first lines of its log and, for a suite of verify-all.sh's `--e2e-offloaded`
list, the class it was moved off the macOS E2E list with (`# offload S: why`,
`# offload R: why` or `# offload split: why`). A log without such blocks (a gate that failed outside the
pool, a plain script) gets its first `FAIL` line and the lines around it.
"""
import os
import re
import sys

HEAD_LINES = 40
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def name_of(cmd):
    # Same as run-e2e-parallel.sh / e2e-shards.py.
    m = re.search(r"([A-Za-z0-9_.-]+/(?:e2e|tests)/[A-Za-z0-9_.-]+/run_[A-Za-z0-9_]+\.sh|[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/run_[A-Za-z0-9_]+\.sh|scripts/[A-Za-z0-9_.-]+\.sh)", cmd)
    return m.group(1) if m else cmd[:80]


def offload_classes():
    """suite name -> `S` / `R: why` from verify-all.sh's offload list."""
    out, why = {}, None
    try:
        src = open(os.path.join(ROOT, "scripts", "verify-all.sh"), encoding="utf-8").read().split("\n")
    except OSError:
        return out
    on = False
    for line in src:
        t = line.strip()
        if t == "cat >> \"$E2E_OFFLOAD\" <<'E2E'":
            on = True
            continue
        if on and t == "E2E":
            break
        if not on:
            continue
        m = re.match(r"# offload (S|R|split)\b:?\s*(.*)$", t)
        if m:
            why = m.group(1) + (": " + m.group(2)[:160] if m.group(2) else "")
        elif t and not t.startswith("#"):
            out[name_of(t)] = why or "?"
            why = None
    return out


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    title, path = sys.argv[1], sys.argv[2]
    try:
        lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    except OSError as e:
        print("## %s: failed\n\nno log (%s)\n" % (title, e))
        return
    classes = offload_classes()
    blocks = []
    for i, line in enumerate(lines):
        m = re.search(r"\[FAIL\] (\S+(?: \[[0-9]+/[0-9]+\])?) \(", line)
        if m:
            body = []
            for l in lines[i + 1:]:
                if (re.search(r"\[(PASS|FAIL)\] ", l) or re.search(r"run-e2e-parallel: [0-9]+ passed", l)) and body:
                    break
                body.append(l)
                if len(body) >= HEAD_LINES:
                    break
            blocks.append((m.group(1), line.strip(), body))
    print("## %s: failed\n" % title)
    if blocks:
        print("| suite | moved off macOS as |\n|---|---|")
        for name, _, _ in blocks:
            print("| `%s` | %s |" % (name, classes.get(name.split(" [")[0], "-")))
        print()
        for name, head, body in blocks:
            print("### `%s`\n\n```\n%s\n%s\n```\n" % (name, head, "\n".join(body)))
        return
    k = next((i for i, l in enumerate(lines) if "FAIL" in l), None)
    if k is None:
        k = max(len(lines) - HEAD_LINES, 0)
    print("```\n%s\n```\n" % "\n".join(lines[max(k - 5, 0):k + HEAD_LINES]))


if __name__ == "__main__":
    main()
