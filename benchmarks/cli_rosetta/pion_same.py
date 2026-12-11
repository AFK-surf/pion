"""The five Pion implementations of relman-min differ only where they are
meant to: argument parsing (`cli`, hand-written, `cli_lex`, `argp`) and, in
`pion_small`, the fetch configuration (`small_request`). Every other
function must be the same text in all five, so that the differences between
their rows in RESULTS.md come from those parts alone.

  python3 benchmarks/cli_rosetta/pion_same.py          # check (exit 1 on drift)
  python3 benchmarks/cli_rosetta/pion_same.py --self-test
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
FILES = {
    "pion (cli 0.3.1)": os.path.join(ROOT, "examples", "relman-min", "src", "main.pion"),
    "pion (hand-written args)": os.path.join(HERE, "pion_noargs", "src", "main.pion"),
    "pion (cli_lex)": os.path.join(HERE, "pion_lex", "src", "main.pion"),
    "pion (size first)": os.path.join(HERE, "pion_small", "src", "main.pion"),
    "pion (argp)": os.path.join(HERE, "pion_argp", "src", "main.pion"),
}
# Functions every implementation has, the same text in all of them.
SHARED = ["out", "fail", "cmd_api", "cmd_download", "cmd_config", "reads_back", "valid_utf8", "cmd_run"]
# Functions some implementations share: (name, the implementations).
SHARED_SOME = [
    ("usage", ["pion (hand-written args)", "pion (cli_lex)", "pion (size first)"]),
    ("parse_and_run", ["pion (cli_lex)", "pion (size first)"]),
]
# The one allowed difference: pion_small builds its requests with
# `small_request(url)` where the others write `fetch::request("GET", url)`.
NORMALIZE = {"pion (size first)": [("small_request(url)", 'fetch::request("GET", url)')]}


def functions(text):
    """`{name: text}` of the top-level functions (from `fn` to the closing
    `}` at column 0)."""
    lines = text.split("\n")
    out = {}
    i = 0
    while i < len(lines):
        m = re.match(r"^(?:pub )?fn (\w+)\(", lines[i])
        if m:
            j = i
            while j < len(lines) and lines[j] != "}":
                j += 1
            out[m.group(1)] = "\n".join(lines[i:j + 1])
            i = j
        i += 1
    return out


def drift(texts):
    """What differs, as messages (empty: none)."""
    fns = {}
    for name, text in texts.items():
        for a, b in NORMALIZE.get(name, []):
            text = text.replace(a, b)
        fns[name] = functions(text)
    msgs = []
    for fn, names in [(f, list(texts)) for f in SHARED] + SHARED_SOME:
        first = names[0]
        if fn not in fns[first]:
            msgs.append("%s: no fn %s" % (first, fn))
            continue
        for n in names[1:]:
            if fns[n].get(fn) != fns[first][fn]:
                msgs.append("fn %s: %s differs from %s" % (fn, n, first))
    return msgs


def self_test():
    base = 'fn out(w : World) -> Unit {\n  1\n}\n'
    good = {n: base for n in FILES}
    bad = dict(good)
    bad["pion (cli_lex)"] = base.replace("1", "2")
    old = (SHARED[:], SHARED_SOME[:])
    SHARED[:] = ["out"]
    SHARED_SOME[:] = []
    try:
        ok = drift(good) == [] and drift(bad) == ["fn out: pion (cli_lex) differs from pion (cli 0.3.1)"]
    finally:
        SHARED[:], SHARED_SOME[:] = old
    print("[%s] pion_same self-test" % ("PASS" if ok else "FAIL"))
    return ok


def main():
    if "--self-test" in sys.argv[1:]:
        sys.exit(0 if self_test() else 1)
    texts = {n: open(p, encoding="utf-8").read() for n, p in FILES.items()}
    msgs = drift(texts)
    for m in msgs:
        print("[FAIL] pion_same: " + m)
    if not msgs:
        print("[PASS] pion_same: %d shared functions are the same text in the %d Pion implementations" % (len(SHARED) + len(SHARED_SOME), len(FILES)))
    sys.exit(1 if msgs else 0)


if __name__ == "__main__":
    main()
