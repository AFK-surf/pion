#!/usr/bin/env python3
"""Generate compiler/src/cli/docs_index.pion, the data behind `pionc docs` (SPEC.md §5.11).

Sources (single source of truth, nothing is copied by hand):
  docs/pionc-docs.md              curated topics and entries
  docs/diagnostics.md             first paragraph of every `### E_*` / `L_*` section
  compiler/src/core/types.pion    built-in method lists (`check_method_call`,
                                  `check_int_bitop_method`) and `World` builtins
                                  (`is_world_builtin`)
  compiler/src/core/weak.pion     `Strong` / `Weak` constructors
  compiler/src/cli/main.pion      `drv_usage_text()` usage lines
  compiler/src/{core,cli}/*.pion  every diagnostic code the compiler emits
  SPEC.md                         section headings referenced as `§N.N`

Usage:
  python3 scripts/gen-docs-index.py          # rewrite the module
  python3 scripts/gen-docs-index.py --check  # fail if the module is stale or a fact drifted

Pure Python 3 standard library; deterministic output (no time stamps or paths).
"""
from __future__ import annotations

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CURATED = "docs/pionc-docs.md"
DIAG_MD = "docs/diagnostics.md"
TYPES = "compiler/src/core/types.pion"
WEAK = "compiler/src/core/weak.pion"
MAIN = "compiler/src/cli/main.pion"
SPEC = "SPEC.md"
OUT = "compiler/src/cli/docs_index.pion"

MAX_BYTES = 45_000  # hard cap on the embedded index (the spec target is 20-40 KB)
MIN_BYTES = 8_000   # guards against a parser bug silently dropping most entries
TOPIC_ORDER = ["syntax", "types", "verify", "builtins", "errors", "cli", "world"]

# Type-checker receiver arms -> the name agents write.
TY_NAMES = {
    "TInt": "Int", "TInt64": "Int64", "TUInt": "UInt", "TUInt64": "UInt64",
    "TInt8": "Int8", "TByte": "Byte", "TChar": "Char", "TDouble": "Double",
    "TFloat": "Float", "TString": "String", "TStringBuilder": "StringBuilder",
    "TBytes": "Bytes", "TStrView": "StrView", "TBytesView": "BytesView",
    "TArray": "Array", "TFixedArray": "FixedArray", "TImmArray": "ImmArray",
    "TMap": "Map", "TChannel": "Channel", "TMutex": "Mutex",
    "TStrong": "Strong", "TWeak": "Weak",
    "TAtomicInt": "AtomicInt", "TOption": "Option", "TResult": "Result",
}
BITOP_TYPES = ["Int", "Int64", "UInt", "UInt64"]
NUMERIC_ORD_TYPES = ["Int", "Int8", "Int64", "UInt", "UInt64", "Byte", "Float", "Double"]


class DocsError(Exception):
    pass


def read(rel: str) -> str:
    with open(os.path.join(ROOT, rel), "r", encoding="utf-8") as f:
        return f.read()


def fn_body(src: str, name: str, rel: str) -> list[str]:
    lines = src.split("\n")
    for i, line in enumerate(lines):
        if re.match(r"^(pub )?fn " + re.escape(name) + r"\b", line):
            j = i + 1
            while j < len(lines) and not lines[j].startswith("}"):
                j += 1
            return lines[i:j]
    raise DocsError(f"{rel}: function `{name}` not found (the extractor needs updating)")


# ---------------------------------------------------------------- extraction

def builtin_methods(types_src: str) -> dict[str, list[str]]:
    out: dict[str, set[str]] = {}
    arm = None
    for line in fn_body(types_src, "check_method_call", TYPES):
        m = re.match(r"^    (T[A-Za-z0-9]+)\b.*=>", line)
        if m:
            arm = TY_NAMES.get(m.group(1))
        if arm:
            for mm in re.finditer(r'method_name == "(\w+)"', line):
                out.setdefault(arm, set()).add(mm.group(1))
    bit = set(re.findall(r'method_name == "(\w+)"', "\n".join(fn_body(types_src, "check_int_bitop_method", TYPES))))
    for t in BITOP_TYPES:
        out.setdefault(t, set()).update(bit)
    ord_m = set(re.findall(r'method_name == "(\w+)"', "\n".join(fn_body(types_src, "check_numeric_ord_method", TYPES))))
    for t in NUMERIC_ORD_TYPES:
        out.setdefault(t, set()).update(ord_m)
    for t in TY_NAMES.values():
        if t not in out:
            raise DocsError(f"{TYPES}: no built-in methods found for `{t}` (the extractor needs updating)")
    return {k: sorted(v) for k, v in out.items()}


def check_tc_builtin_method_names(types_src: str, expected: dict[str, list[str]]) -> None:
    """Ensure `tc_builtin_method_names` in types.pion never drifts from `check_method_call`."""
    found: dict[str, set[str]] = {}
    arm = None
    for line in fn_body(types_src, "tc_builtin_method_names", TYPES):
        m = re.match(r"^    (T[A-Za-z0-9]+)\b.*=>", line)
        if m:
            arm = TY_NAMES.get(m.group(1))
        if arm:
            for mm in re.finditer(r'"(\w+)"', line):
                found.setdefault(arm, set()).add(mm.group(1))
    for ty, exp_list in expected.items():
        got = sorted(found.get(ty, set()))
        if got != exp_list:
            missing = sorted(set(exp_list) - set(got))
            extra = sorted(set(got) - set(exp_list))
            raise DocsError(
                f"{TYPES}: `tc_builtin_method_names` drifted for `{ty}` "
                f"(missing={missing}, extra={extra})"
            )


def world_builtins(types_src: str) -> list[str]:
    names = re.findall(r'name == "(\w+)"', "\n".join(fn_body(types_src, "is_world_builtin", TYPES)))
    if len(names) < 10:
        raise DocsError(f"{TYPES}: `is_world_builtin` list not found")
    return names


def usage_lines(main_src: str) -> list[str]:
    body = "\n".join(fn_body(main_src, "drv_usage_text", MAIN))
    out = []
    for lit in re.findall(r'"((?:[^"\\]|\\.)*)"', body):
        lit = lit.replace("\\n", "\n").replace('\\"', '"').replace("\\\\", "\\")
        for line in lit.split("\n"):
            line = line.strip()
            if line.startswith("pionc "):
                out.append(line)
    if len(out) < 10:
        raise DocsError(f"{MAIN}: usage lines of `drv_usage_text` not found")
    return out


def emitted_codes() -> set[str]:
    codes: set[str] = set()
    for d in ("compiler/src/core", "compiler/src/cli"):
        for fname in sorted(os.listdir(os.path.join(ROOT, d))):
            if not fname.endswith(".pion") or fname.endswith("_test.pion") or fname == "docs_index.pion":
                continue
            codes.update(re.findall(r'"([EL]_[A-Z0-9_]*[A-Z0-9])[":]', read(f"{d}/{fname}")))
    return codes


def diag_sections(md: str) -> list[tuple[str, str]]:
    out = []
    for sec in re.split(r"^### ", md, flags=re.M)[1:]:
        head, _, rest = sec.partition("\n")
        code = head.strip()
        if not re.fullmatch(r"[EL]_[A-Z0-9_]+", code):
            continue
        para = " ".join(rest.strip().split("\n\n")[0].split())
        if not para or para.startswith("```"):
            raise DocsError(f"{DIAG_MD}: `{code}` has no leading description paragraph")
        out.append((code, para))
    return out


def spec_sections(spec: str) -> set[str]:
    secs = set()
    for m in re.finditer(r"^#{2,4} (\d+(?:\.\d+)*)\.? ", spec, flags=re.M):
        secs.add(m.group(1))
    return secs


# ---------------------------------------------------------------- curated source

class Entry:
    def __init__(self, topic: str, key: str, aliases: list[str], ref: str, title: str, body: list[str], origin: str):
        self.topic, self.key, self.aliases, self.ref, self.title = topic, key, aliases, ref, title
        self.body, self.origin = body, origin


def parse_curated(text: str) -> tuple[list[tuple[str, str]], list[Entry]]:
    text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
    topics: list[tuple[str, str]] = []
    entries: list[Entry] = []
    cur = None
    for n, line in enumerate(text.split("\n"), 1):
        where = f"{CURATED}: line {n}"
        if line.startswith("## "):
            m = re.fullmatch(r"## ([a-z]+) — (.+)", line)
            if not m:
                raise DocsError(f"{where}: topic heading must be `## <topic> — <title>`")
            topics.append((m.group(1), m.group(2).strip()))
            cur = None
        elif line.startswith("### "):
            parts = [p.strip() for p in line[4:].split(" | ")]
            if len(parts) != 4 or not topics:
                raise DocsError(f"{where}: entry heading must be `### <key> | <aliases> | <§ref|-> | <title>`")
            key, al, ref, title = parts
            aliases = [] if al == "-" else [a.strip() for a in al.split(",")]
            for tok in [key] + aliases:
                if not tok or re.search(r"\s", tok):
                    raise DocsError(f"{where}: key/alias `{tok}` must be non-empty and contain no spaces")
            cur = Entry(topics[-1][0], key, aliases, ref, title, [], where)
            entries.append(cur)
        elif cur is not None:
            cur.body.append(line.rstrip())
        elif line.strip():
            raise DocsError(f"{where}: text outside an entry")
    return topics, entries


def clean_body(lines: list[str]) -> list[str]:
    out: list[str] = []
    for line in lines:
        if not line.strip():
            continue  # blank lines are dropped: the blob is line-structured
        out.append(line)
    return out


# ---------------------------------------------------------------- build + validate

def build() -> tuple[str, dict]:
    curated_topics, entries = parse_curated(read(CURATED))
    types_src = read(TYPES)
    main_src = read(MAIN)
    methods = builtin_methods(types_src)
    check_tc_builtin_method_names(types_src, methods)
    wb = world_builtins(types_src)
    usage = usage_lines(main_src)
    codes = emitted_codes()
    diag = diag_sections(read(DIAG_MD))
    specs = spec_sections(read(SPEC))

    names = [t for t, _ in curated_topics]
    if names != TOPIC_ORDER:
        raise DocsError(f"{CURATED}: topics must be exactly {TOPIC_ORDER} in this order, found {names}")

    # errors: docs/diagnostics.md first, then curated codes; exact coverage of emitted codes.
    curated_err = [e for e in entries if e.topic == "errors"]
    diag_codes = [c for c, _ in diag]
    for e in curated_err:
        if e.key in diag_codes:
            raise DocsError(f"{e.origin}: `{e.key}` is documented in {DIAG_MD}; remove the duplicate")
    err_entries = []
    for code, para in diag:
        # The first sentence is the entry (it names the problem and usually the fix);
        # the rest of the explanation and the before/after examples stay in
        # docs/diagnostics.md, which the topic title names.
        title = re.split(r"(?<=[.!?])\s+(?=[A-Z`])", para, maxsplit=1)[0]
        body: list[str] = []
        err_entries.append(Entry("errors", code, [], "-", title, body, f"{DIAG_MD}: {code}"))
    documented = set(diag_codes) | {e.key for e in curated_err}
    missing = sorted(codes - documented)
    stale = sorted(documented - codes)
    if missing:
        raise DocsError(
            "diagnostic codes emitted by the compiler but undocumented: " + ", ".join(missing)
            + f" (add a `### E_X | - | §ref | title` entry under `## errors` in {CURATED})")
    if stale:
        raise DocsError("documented diagnostic codes the compiler no longer emits: " + ", ".join(stale))

    # builtins: append the generated method lists.
    covered: set[str] = set()
    for e in entries:
        if e.topic != "builtins":
            continue
        for tok in [e.key] + e.aliases:
            if tok in methods:
                e.body.append(f"methods({tok}): " + " ".join(methods[tok]))
                covered.add(tok)
    uncovered = sorted(set(methods) - covered)
    if uncovered:
        raise DocsError(f"{CURATED}: no `builtins` entry key/alias for built-in type(s): " + ", ".join(uncovered))

    # cli: every usage line of drv_usage_text() belongs to exactly one entry.
    claimed: list[str] = []
    for e in entries:
        if e.topic != "cli":
            continue
        mine = []
        for u in usage:
            head = u.split()[1]
            alts = head.split("|")
            if e.key in alts or "--" + e.key in alts:
                mine.append(u)
        if not mine:
            raise DocsError(f"{e.origin}: no `pionc {e.key}` line in drv_usage_text()")
        claimed.extend(mine)  # `pionc docs` prepends these at run time (no duplicate text)
    unclaimed = [u for u in usage if claimed.count(u) != 1]
    if unclaimed:
        raise DocsError(f"{CURATED}: usage lines not owned by exactly one `cli` entry: " + "; ".join(unclaimed))

    # world: append the World-gated builtin list.
    for e in entries:
        if e.topic == "world" and e.key == "World":
            e.body.append("World-gated builtins (first argument `world`): " + " ".join(wb))
            break
    else:
        raise DocsError(f"{CURATED}: missing `world` entry `World`")

    ordered: list[Entry] = []
    for t in TOPIC_ORDER:
        ordered.extend(e for e in entries if e.topic == t)
        if t == "errors":
            ordered.extend(err_entries)

    # global validation
    all_keys: dict[str, str] = {}
    types_lits = set(re.findall(r'"(\w+)"', types_src + read(WEAK)))
    for e in ordered:
        k = e.topic + "/" + e.key
        if k in all_keys:
            raise DocsError(f"{e.origin}: duplicate entry `{k}`")
        all_keys[k] = e.origin
        if e.ref != "-":
            m = re.fullmatch(r"§(\d+(?:\.\d+)*)", e.ref)
            if not m or m.group(1) not in specs:
                raise DocsError(f"{e.origin}: `{e.ref}` is not a SPEC.md section")
        e.body = clean_body(e.body)
        if not e.body and e.topic not in ("cli", "errors"):  # cli: usage line added at run time
            raise DocsError(f"{e.origin}: empty body")
        text = "\n".join([e.title] + e.body)
        for line in e.body:
            if line.startswith("@"):
                raise DocsError(f"{e.origin}: body lines must not start with `@`")
            if line.strip() in ("-", "*"):
                raise DocsError(f"{e.origin}: empty bullet line")
        for ref in re.findall(r"§(\d+(?:\.\d+)*)", text):
            if ref not in specs:
                raise DocsError(f"{e.origin}: `§{ref}` is not a SPEC.md section")
        for code in re.findall(r"\b([EL]_[A-Z0-9_]*[A-Z0-9])\b", text):
            if code not in codes:
                raise DocsError(f"{e.origin}: mentions `{code}`, which the compiler does not emit")
        for ty, meth in re.findall(r"\b([A-Z][A-Za-z0-9]*)::([a-z_][a-z0-9_]*)\b", text):
            if ty in methods and meth not in methods[ty] and meth not in types_lits:
                raise DocsError(f"{e.origin}: `{ty}::{meth}` is not a built-in method or constructor")

    # serialize. No totals or per-topic counts in the output (`pionc docs`
    # counts at load time): two changes adding entries in different places
    # then merge to exactly what regenerating would write.
    out: list[str] = []
    counts = {t: 0 for t in TOPIC_ORDER}
    for e in ordered:
        counts[e.topic] += 1
    for t, title in curated_topics:
        out.append(f"@T {t} {title}")
    cur = None
    for e in ordered:
        if e.topic != cur:
            out.append(f"@S {e.topic}")  # the entries that follow belong to this topic
            cur = e.topic
        al = ",".join(e.aliases) if e.aliases else "-"
        out.append(f"@E {e.key} {al} {e.ref} {e.title}")
        out.extend(e.body)
    blob = "\n".join(out)
    if "\r" in blob or "\t" in blob:
        raise DocsError("index text must not contain tabs or carriage returns")
    size = len(blob.encode("utf-8"))
    if size > MAX_BYTES:
        raise DocsError(f"embedded index is {size} B > {MAX_BYTES} B cap: tighten {CURATED}")
    if size < MIN_BYTES:
        raise DocsError(f"embedded index is only {size} B: an extractor dropped entries")

    pion = [
        "///|",
        "// Generated by scripts/gen-docs-index.py from docs/pionc-docs.md, docs/diagnostics.md,",
        "// compiler/src/core/types.pion and compiler/src/cli/main.pion. Do not edit by hand:",
        "// edit the sources and run `python3 scripts/gen-docs-index.py`.",
        "fn docs_index_text() -> String {",
    ]
    for line in out:
        pion.append("  #|" + line)
    pion.append("}")
    stats = {"bytes": size, "entries": len(ordered), "topics": counts}
    return "\n".join(pion) + "\n", stats


def main(argv: list[str]) -> int:
    check = False
    for a in argv:
        if a == "--check":
            check = True
        else:
            print("usage: gen-docs-index.py [--check]", file=sys.stderr)
            return 2
    try:
        text, stats = build()
    except DocsError as e:
        print(f"gen-docs-index: FAIL: {e}", file=sys.stderr)
        return 1
    path = os.path.join(ROOT, OUT)
    summary = f"{stats['entries']} entries, {stats['bytes']} B index text ({stats['topics']})"
    if check:
        try:
            with open(path, "r", encoding="utf-8") as f:
                cur = f.read()
        except OSError:
            cur = ""
        if cur != text:
            print(f"gen-docs-index: FAIL: {OUT} is stale; run `python3 scripts/gen-docs-index.py`", file=sys.stderr)
            return 1
        print(f"[PASS] gen-docs-index --check: {summary}")
        return 0
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    print(f"wrote {OUT}: {summary}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
