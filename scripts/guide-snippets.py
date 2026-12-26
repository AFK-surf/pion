#!/usr/bin/env python3
"""Keep the code blocks of a guide equal to code that is built and tested.

A code block in the guide preceded by

    <!-- snippet: examples/cli-guide/src/main.pion#color-level -->

must equal the region of that file between

    // guide:begin color-level
    ...
    // guide:end

(`#` instead of `//` in TOML), with the common indentation removed.
Inside a region,

    // guide:elide ...
    ...
    // guide:resume

shows as one line `...` (whatever follows `guide:elide`) at the marker's
indentation, so a block can leave out what does not matter where it is shown.

Benchmark numbers are not copied by hand either: a line

    <!-- results: linux: pion (cli 0.3.1); pion (cli_lex) -->

before a table says that the table's next row containing `N lines, S KB`
pairs must give, in that order, the Lines and Size columns of those rows of
the Linux table of benchmarks/cli_rosetta/RESULTS.md.

Every `pion` and `toml` code block of the guide needs a marker: a source as
above, or, for a block that is not code of the examples (a sketch, a
signature), `<!-- snippet: unchecked: <why> -->` with a reason. A block with
neither fails the check. Fences are read as CommonMark reads top-level ones:
up to 3 spaces, then 3 or more backticks or tildes, closed only by a run of
the same character at least as long; what is inside a fence is text. Fences
inside other containers are not read: a fence in a block quote (`> ~~~`) is
an error, so the guide does not put code there.

  guide-snippets.py --check [guide.md ...]   fail if a block differs, a region
                                             is missing, or a region is unused
  guide-snippets.py --write [guide.md ...]   rewrite the blocks from the code
  guide-snippets.py --self-test              the checker against guides it
                                             must refuse (and one it accepts)

Paths in the markers are relative to the repository root. Default guide:
docs/cli-guide.md.
"""
import os
import re
import sys

# Output is UTF-8 whatever the locale says (a Windows console or pipe
# defaults to cp1252, and a caller decodes this output as UTF-8).
sys.stdout.reconfigure(encoding="utf-8")
sys.stderr.reconfigure(encoding="utf-8")

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MARK = re.compile(r"^<!-- snippet: (\S+)#([\w-]+) -->$")
UNCHECKED = re.compile(r"^<!-- snippet: unchecked:(.*)-->$")
RESULTS_MARK = re.compile(r"^<!-- results: (linux|macos): (.+) -->$")
PAIR = re.compile(r"(\d+) lines, ([\d.]+ (?:KB|MB))")


def results_rows(table):
    """impl name -> (lines, size) from RESULTS.md's Linux or macOS table."""
    head = "## Linux x86_64" if table == "linux" else "## macOS ARM64"
    with open(os.path.join(ROOT, "benchmarks", "cli_rosetta", "RESULTS.md"), encoding="utf-8") as f:
        text = f.read()
    part = text[text.index(head):]
    part = part[: part.index("\n## ", 1)] if "\n## " in part[1:] else part
    rows, cols = {}, None
    for line in part.split("\n"):
        if not line.startswith("|"):
            continue
        cells = [c.strip() for c in line.strip("|").split("|")]
        if cols is None:
            cols = cells
            continue
        if set(cells[0]) <= set("-: "):
            continue
        name = cells[0].strip("*")
        name = re.sub(r" \(rustls\)| \(OpenSSL\)| \(\+ std\.http\)| \(Security\.framework\)", "", name)
        rows[name] = (cells[cols.index("Lines")], cells[cols.index("Size")])
    return rows
CHECKED_LANGS = ("pion", "toml")
REGION = re.compile(r"^\s*(?://|#) guide:(begin|end|elide|resume)\b ?(.*)$")


def regions(path):
    """name -> list of lines, for every region of the file at `path`."""
    out = {}
    name, body, eliding = None, [], False
    with open(os.path.join(ROOT, path), encoding="utf-8") as f:
        lines = f.read().split("\n")
    for no, line in enumerate(lines, 1):
        m = REGION.match(line)
        where = "%s:%d" % (path, no)
        if not m:
            if name is not None and not eliding:
                body.append(line)
            continue
        kind, arg = m.group(1), m.group(2).strip()
        if kind == "begin":
            if name is not None:
                raise SystemExit("%s: guide:begin inside region %s" % (where, name))
            if not arg or arg in out:
                raise SystemExit("%s: region needs a new name" % where)
            name, body = arg, []
        elif name is None:
            raise SystemExit("%s: guide:%s outside a region" % (where, kind))
        elif kind == "elide":
            if eliding:
                raise SystemExit("%s: guide:elide inside guide:elide" % where)
            indent = line[: len(line) - len(line.lstrip())]
            body.append(indent + (arg or "..."))
            eliding = True
        elif kind == "resume":
            if not eliding:
                raise SystemExit("%s: guide:resume without guide:elide" % where)
            eliding = False
        else:
            if eliding:
                raise SystemExit("%s: guide:end inside guide:elide" % where)
            out[name] = dedent(body)
            name = None
    if name is not None:
        raise SystemExit("%s: region %s has no guide:end" % (path, name))
    return out


def dedent(body):
    widths = [len(l) - len(l.lstrip()) for l in body if l.strip()]
    cut = min(widths) if widths else 0
    return [l[cut:] if l.strip() else "" for l in body]


FENCE_OPEN = re.compile(r"^( {0,3})(`{3,}|~{3,})(.*)$")


# A fence opened inside a block quote, at any depth.
QUOTED_FENCE = re.compile(r"^ {0,3}>(?: {0,4}>)*\s{0,4}(`{3,}|~{3,})")


def fence_open(line):
    """(char, length, language) when `line` opens a fenced code block
    (CommonMark: up to 3 spaces, then 3 or more backticks or tildes; a
    backtick fence's info string has no backtick), else None."""
    m = FENCE_OPEN.match(line)
    if not m:
        return None
    run, info = m.group(2), m.group(3)
    if run[0] == "`" and "`" in info:
        return None
    words = info.strip().split()
    return run[0], len(run), words[0] if words else ""


def fence_closes(line, char, length):
    """Whether `line` closes a fence opened by `length` x `char`: up to 3
    spaces, at least as many of the same character, then only spaces."""
    m = re.match(r"^ {0,3}(" + re.escape(char) + r"+)[ \t]*$", line)
    return bool(m) and len(m.group(1)) >= length


def process(guide, write):
    with open(guide, encoding="utf-8") as f:
        lines = f.read().split("\n")
    cache, used, errors, out = {}, set(), [], []
    i = 0
    while i < len(lines):
        line = lines[i]
        if QUOTED_FENCE.match(line):
            errors.append("%s:%d: a code fence inside a block quote (not checked: write code blocks outside quotes)" % (guide, i + 1))
        fo = fence_open(line)
        if fo:
            char, length, lang = fo
            end = i + 1
            while end < len(lines) and not fence_closes(lines[end], char, length):
                end += 1
            prev = lines[i - 1].strip() if i > 0 else ""
            m = MARK.match(prev)
            if lang in CHECKED_LANGS and not m and not UNCHECKED.match(prev):
                errors.append("%s:%d: a %s block without a snippet marker (a source, or `unchecked: <why>`)" % (guide, i + 1, lang))
            if m and end == len(lines):
                errors.append("%s:%d: unclosed code fence" % (guide, i + 1))
            if m and end < len(lines):
                path, name = m.group(1), m.group(2)
                if path not in cache:
                    cache[path] = regions(path)
                want = cache[path].get(name)
                have = lines[i + 1 : end]
                if want is None:
                    errors.append("%s:%d: no region %s in %s" % (guide, i, name, path))
                else:
                    used.add((path, name))
                    if have != want:
                        errors.append("%s:%d: block differs from %s#%s" % (guide, i + 2, path, name))
                    if write:
                        have = want
                out.append(line)
                out.extend(have)
                out.append(lines[end])
            else:
                out.extend(lines[i : end + 1])
            i = end + 1
            continue
        out.append(line)
        rm = RESULTS_MARK.match(line.strip())
        if rm:
            names = [n.strip() for n in rm.group(2).split(";")]
            rows = results_rows(rm.group(1))
            row = next((l for l in lines[i + 1 : i + 12] if PAIR.search(l)), None)
            got = PAIR.findall(row or "")
            want = []
            for n in names:
                if n not in rows:
                    errors.append("%s:%d: no row %r in the %s table of RESULTS.md" % (guide, i + 1, n, rm.group(1)))
                else:
                    want.append(rows[n])
            if got != want:
                errors.append("%s:%d: numbers %s differ from RESULTS.md %s" % (guide, i + 1, got, want))
        u = UNCHECKED.match(line.strip())
        if u and not u.group(1).strip():
            errors.append("%s:%d: `snippet: unchecked` needs a reason" % (guide, i + 1))
        if MARK.match(line.strip()) and (i + 1 >= len(lines) or not fence_open(lines[i + 1])):
            errors.append("%s:%d: a snippet marker must be followed by a code fence" % (guide, i + 1))
        i += 1
    for path, regs in sorted(cache.items()):
        for name in sorted(regs):
            if (path, name) not in used:
                errors.append("%s: region %s is not shown in %s" % (path, name, guide))
    return "\n".join(out), errors, len(used)


def self_test():
    """The checker on small guides: each `bad` one must be refused for the
    reason named, the `good` one accepted."""
    import tempfile
    src = "README.md"  # a file with no regions
    cases = [
        ("bad", "a pion block without a snippet marker", "text\n\n```pion\nlet x = 1\n```\n"),
        ("bad", "a toml block without a snippet marker", "```toml\n[test]\n```\n"),
        ("bad", "needs a reason", "<!-- snippet: unchecked: -->\n```pion\nlet x = 1\n```\n"),
        ("bad", "no region", "<!-- snippet: %s#nothing -->\n```pion\nlet x = 1\n```\n" % src),
        ("bad", "differ from RESULTS.md", "<!-- results: linux: pion (cli 0.3.1) -->\n| a | b |\n|---|---|\n| x | 1 lines, 1.0 KB |\n"),
        ("good", "", "<!-- snippet: unchecked: a sketch of a signature -->\n```pion\nfn f() -> Int\n```\n\n```sh\nls\n```\n"),
        # CommonMark fences: tildes, longer runs, indentation, closing runs.
        ("bad", "a pion block without a snippet marker", "~~~pion\nlet x = 1\n~~~\n"),
        ("bad", "a pion block without a snippet marker", "   ```` pion extra\nlet x = 1\n````\n"),
        ("bad", "a toml block without a snippet marker", "~~~~ toml\n[a]\n~~~~~\n"),
        # A shorter or other closing run does not close: the pion line inside
        # a four-backtick block is text, the block after it is checked.
        ("good", "", "````md\n```pion\nlet x = 1\n```\n````\n"),
        ("good", "", "~~~md\n```pion\n~~~\n"),
        ("bad", "a pion block without a snippet marker", "````md\n```\n````\n```pion\nlet x = 1\n```\n"),
        # Block quotes may not hold code blocks.
        ("bad", "inside a block quote", "> ~~~pion\n> let x = 1\n> ~~~\n"),
        ("bad", "inside a block quote", "> > ```toml\n> > [a]\n> > ```\n"),
        ("good", "", "> a quote, `inline` and no fence\n"),
        # Backtick info strings cannot hold a backtick: not a fence.
        ("good", "", "```pion `x`\nlet x = 1\n"),
        ("bad", "unclosed code fence", "<!-- snippet: %s#nothing -->\n~~~pion\nlet x = 1\n```\n" % src),
        ("bad", "must be followed by a code fence", "<!-- snippet: %s#nothing -->\n\n```pion\nlet x = 1\n```\n" % src),
    ]
    failed = 0
    for kind, reason, text in cases:
        fd, path = tempfile.mkstemp(suffix=".md")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        try:
            _, errors, _ = process(path, False)
        finally:
            os.remove(path)
        ok = (not errors) if kind == "good" else any(reason in e for e in errors)
        if not ok:
            failed += 1
            sys.stderr.write("[FAIL] guide-snippets self-test: %s guide %r: %s\n" % (kind, text[:40], errors))
    if failed:
        return 1
    print("[PASS] guide-snippets self-test: %d guides" % len(cases))
    return 0


def main(argv):
    if argv and argv[0] == "--self-test":
        return self_test()
    if not argv or argv[0] not in ("--check", "--write"):
        sys.stderr.write(__doc__)
        return 2
    write = argv[0] == "--write"
    guides = argv[1:] or [os.path.join(ROOT, "docs", "cli-guide.md")]
    failed = False
    for guide in guides:
        text, errors, n = process(guide, write)
        if write:
            with open(guide, "w", encoding="utf-8") as f:
                f.write(text)
            errors = [e for e in errors if "block differs" not in e]
        for e in errors:
            sys.stderr.write("[FAIL] %s\n" % e)
        if errors:
            failed = True
        else:
            print("[PASS] guide-snippets: %d blocks of %s match the code" % (n, os.path.relpath(guide, ROOT)))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
