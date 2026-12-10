#!/usr/bin/env python3
"""One sentence per line (semantic line breaks) for long prose lines in SPEC.md.

    python3 scripts/spec-linebreak.py [--check] [--limit N] [FILE]

Rewrites every prose line longer than --limit characters (default 200) so
that each sentence starts a line of its own; Markdown renders the result
exactly as before, because a line break inside a paragraph or list item is a
soft break (whitespace). Two PRs that touch different sentences of one entry
then no longer conflict.

A line is split only where that cannot change the Markdown:
  * never inside a fenced code block, a table row, a heading, an HTML line or
    a link reference definition;
  * never inside an inline code span, a link or image (`[...](...)`), or
    `**strong**` / `*emphasis*` / `_emphasis_`;
  * only after a sentence end (`.`, `?`, `!`, `;`, optionally followed by a
    closing `)` / quote) followed by a space, never after a common
    abbreviation (e.g., i.e., etc., vs., ...); a single sentence longer than
    800 characters is also split after commas, into pieces of about --limit;
  * never where the next line would begin a new block (a list marker, `#`,
    `>`, `|`, a fence, `<`, a setext underline, a numbered `1.` / `1)`).
Continuation lines take the indentation of the item's content (for a list
item: past its marker), so they stay inside the same paragraph or item.

--check exits 1 (listing the lines) when a rewrite would change FILE, so long
lines cannot grow back. It is idempotent and needs only the standard library.
"""
import os
import re
import sys

ABBREV = {
    "e.g", "i.e", "etc", "vs", "cf", "approx", "resp", "incl", "excl", "no",
    "nos", "fig", "sec", "ch", "vol", "mr", "dr", "st", "al", "ca", "ref",
}
BLOCK_START = re.compile(r"(?:[-*+](?:\s|$)|\d{1,9}[.)](?:\s|$)|#|>|\||```|~~~|<|=+\s*$|-+\s*$|\[[^\]]+\]:)")
# A sentence longer than this is also split after commas.
CLAUSE_LIMIT = 800
LIST_ITEM = re.compile(r"^(\s*)([-*+]|\d{1,9}[.)])(\s+)")
FENCE = re.compile(r"^\s*(```|~~~)")


def content_indent(line):
    m = LIST_ITEM.match(line)
    if m:
        return " " * (len(m.group(1)) + len(m.group(2)) + len(m.group(3)))
    return line[: len(line) - len(line.lstrip(" "))]


def break_points(line):
    """(sentence, clause): indices i such that the line may be split as
    line[:i] / line[i+1:], line[i] being the single space after a sentence
    end, or after a comma for clause."""
    pts = []
    clause = []
    code = 0          # length of the open backtick run, 0 outside code
    link = 0          # [ depth
    paren = 0         # ( depth inside a link destination
    strong = False
    emph_star = False
    emph_us = False
    i = 0
    n = len(line)
    start = len(line) - len(line.lstrip(" "))
    m = LIST_ITEM.match(line)
    if m:
        start = m.end()
    while i < n:
        c = line[i]
        if c == "\\" and code == 0:
            i += 2
            continue
        if c == "`":
            j = i
            while j < n and line[j] == "`":
                j += 1
            run = j - i
            if code == 0:
                code = run
            elif run == code:
                code = 0
            i = j
            continue
        if code:
            i += 1
            continue
        if c == "[":
            link += 1
        elif c == "]" and link:
            link -= 1
            if i + 1 < n and line[i + 1] == "(":
                paren = 1
                i += 2
                while i < n and paren:
                    if line[i] == "(":
                        paren += 1
                    elif line[i] == ")":
                        paren -= 1
                    i += 1
                continue
        elif c == "*":
            j = i
            while j < n and line[j] == "*":
                j += 1
            run = j - i
            if run >= 2:
                strong = not strong
                if run == 3:
                    emph_star = not emph_star
            elif i > start or (i + 1 < n and line[i + 1] != " "):
                # a lone `*` with spaces on both sides is a literal (e.g. `a * b`)
                prev_sp = i == 0 or line[i - 1] == " "
                next_sp = i + 1 >= n or line[i + 1] == " "
                if not (prev_sp and next_sp):
                    emph_star = not emph_star
            i = j
            continue
        elif c == "_":
            prev_word = i > 0 and line[i - 1].isalnum()
            next_word = i + 1 < n and line[i + 1].isalnum()
            if prev_word != next_word:  # intraword `_` never opens or closes emphasis
                emph_us = not emph_us
        elif c == " " and i > start and not (link or strong or emph_star or emph_us):
            rest = line[i + 1:]
            if rest.strip() and not BLOCK_START.match(rest):
                if is_sentence_end(line, i):
                    pts.append(i)
                elif line[i - 1] == ",":
                    clause.append(i)
        i += 1
    return pts, clause


def is_sentence_end(line, i):
    """line[i] is a space; is the text before it the end of a sentence?"""
    j = i - 1
    while j >= 0 and line[j] in ")\"'":
        j -= 1
    if j < 0 or line[j] not in ".?!;":
        return False
    if line[j] == ".":
        k = j - 1
        while k >= 0 and (line[k].isalnum() or line[k] == "."):
            k -= 1
        word = line[k + 1: j].lower()
        if not word or word in ABBREV or re.fullmatch(r"[a-z]", word) or re.fullmatch(r"\d+", word):
            return False
        if "." in word:  # a.b. style abbreviation, a version or a path
            return False
    return True


def rewrite(text, limit):
    out = []
    in_fence = None
    for line in text.split("\n"):
        f = FENCE.match(line)
        if in_fence:
            out.append(line)
            if f and f.group(1) == in_fence:
                in_fence = None
            continue
        if f:
            in_fence = f.group(1)
            out.append(line)
            continue
        s = line.lstrip(" ")
        if (len(line) <= limit or not s or s.startswith(("#", "|", "<", ">"))
                or re.match(r"\[[^\]]+\]:", s) or line.endswith("  ") or line.endswith("\\")):
            out.append(line)
            continue
        sent, clause = break_points(line)
        pts = []
        prev = 0
        for end in sent + [len(line)]:
            # A sentence still longer than CLAUSE_LIMIT is cut at commas too,
            # into pieces of about `limit` characters.
            if end - prev > CLAUSE_LIMIT:
                last = prev
                cands = [c for c in clause if prev < c < end]
                for k, c in enumerate(cands):
                    nxt = cands[k + 1] if k + 1 < len(cands) else end
                    if nxt - last > limit and c - last >= limit // 2:
                        pts.append(c)
                        last = c + 1
            if end < len(line):
                pts.append(end)
            prev = end + 1
        pts.sort()
        if not pts:
            out.append(line)
            continue
        ind = content_indent(line)
        prev = 0
        first = True
        for p in pts:
            piece = line[prev:p]
            out.append(piece if first else ind + piece)
            first = False
            prev = p + 1
        out.append(ind + line[prev:])
    return "\n".join(out)


def main(argv):
    check = False
    limit = 200
    path = None
    args = list(argv)
    while args:
        a = args.pop(0)
        if a == "--check":
            check = True
        elif a == "--limit":
            limit = int(args.pop(0))
        elif a.startswith("--limit="):
            limit = int(a.split("=", 1)[1])
        elif a in ("-h", "--help"):
            print(__doc__)
            return 0
        else:
            path = a
    if path is None:
        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "SPEC.md")
    with open(path, encoding="utf-8", newline="") as f:
        text = f.read()
    new = rewrite(text, limit)
    if check:
        if new != text:
            old_lines = text.split("\n")
            bad = [i + 1 for i, l in enumerate(old_lines) if l != rewrite(l, limit)]
            print("FAIL: %s has %d prose line(s) over %d characters that can be split one sentence per line "
                  "(line %s).\nFix: run `python3 scripts/spec-linebreak.py` (it rewrites them without changing "
                  "the rendered Markdown) and commit the result." % (
                      path, len(bad), limit, ", ".join(map(str, bad[:20])) + (" ..." if len(bad) > 20 else "")),
                  file=sys.stderr)
            return 1
        print("[PASS] spec-linebreak --check: %s" % path)
        return 0
    if new != text:
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(new)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
