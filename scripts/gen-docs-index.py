#!/usr/bin/env python3
"""Generate compiler/src/cli/docs_index.pion, the data behind `pionc docs` (SPEC.md §5.11).

Sources (single source of truth, nothing is copied by hand):
  docs/pionc-docs.md              curated topics and entries
  docs/diagnostics.md             first paragraph of every `### E_*` / `L_*` section
  compiler/src/core/types.pion    built-in method lists (`check_method_call`,
                                  `check_int_bitop_method`)
  compiler/src/core/qbe_p2.pion   binary write suffixes from `bytes_read_ret_ty`
  compiler/src/core/weak.pion     `Strong` / `Weak` constructors
  compiler/src/cli/main.pion      `drv_usage_text()` usage lines
  compiler/src/{core,cli}/*.pion  every diagnostic code the compiler emits
  SPEC.md                         section headings referenced as `§N.N`; the first
                                  sentence of each `std/<pkg>` item of §7
  std/<pkg>/*.pion                every `pub` name of each standard-library package
  README.md                       checked, not read: its `std/<pkg>` list must carry the
                                  same summaries (`readme_std_lines`)
  compiler/src/core/types.pion    the parameter and return types of every `World` builtin
                                  (`world_builtin_sig`), checked against the curated
                                  signatures of `world-builtins`

Usage:
  python3 scripts/gen-docs-index.py          # rewrite the module
  python3 scripts/gen-docs-index.py --check  # fail if the module is stale or a fact drifted

Pure Python 3 standard library; deterministic output (no time stamps or paths).
"""
from __future__ import annotations

import os
import re
import sys

# Output is UTF-8 whatever the locale says (a Windows console or pipe
# defaults to cp1252, and a caller decodes this output as UTF-8).
sys.stdout.reconfigure(encoding="utf-8")
sys.stderr.reconfigure(encoding="utf-8")

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CURATED = "docs/pionc-docs.md"
DIAG_MD = "docs/diagnostics.md"
TYPES = "compiler/src/core/types.pion"
QBE_P2 = "compiler/src/core/qbe_p2.pion"
WEAK = "compiler/src/core/weak.pion"
MAIN = "compiler/src/cli/main.pion"
SPEC = "SPEC.md"
STD = "std"
OUT = "compiler/src/cli/docs_index.pion"

# Caps on the embedded index, by where the text comes from: the hand-written
# topics (prose, World built-in signatures) and the `std` topic this script
# scans from SPEC.md §7 and std/<pkg>/*.pion (package summaries, exported names).
MAX_BYTES = 45_000      # everything but the `std` topic
MAX_STD_BYTES = 12_000  # the generated `std` topic
MIN_BYTES = 8_000   # guards against a parser bug silently dropping most entries
TOPIC_ORDER = ["syntax", "types", "lean", "builtins", "errors", "cli", "world", "std"]
STD_SECTION = "7"  # SPEC.md `## 7. Standard Library (`std/`)`

# Type-checker receiver arms -> the name agents write.
TY_NAMES = {
    "TInt": "Int", "TInt64": "Int64", "TUInt": "UInt", "TUInt64": "UInt64",
    "TInt8": "Int8", "TByte": "Byte", "TChar": "Char", "TDouble": "Double",
    "TFloat": "Float", "TString": "String", "TStringBuilder": "StringBuilder",
    "TBytes": "Bytes", "TImmBytes": "ImmBytes", "TStrView": "StrView",
    "TBytesView": "BytesView", "TImmBytesView": "ImmBytesView",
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
    # Find the declaration and the next flush-left closing brace without
    # splitting the entire compiler source for each extracted function.
    m = re.search(r"^(pub )?fn " + re.escape(name) + r"\b", src, re.M)
    if m:
        end = src.find("\n}", m.start())
        return src[m.start():end if end >= 0 else len(src)].split("\n")
    raise DocsError(f"{rel}: function `{name}` not found (the extractor needs updating)")


# ---------------------------------------------------------------- extraction

def _parse_arm_types(line: str) -> list[str] | None:
    if not re.match(r"^    (?:T[A-Za-z0-9]+|_)\b.*=>", line):
        return None
    head = line.split("=>", 1)[0]
    return [TY_NAMES[t] for t in re.findall(r"T[A-Za-z0-9]+", head) if t in TY_NAMES]


def builtin_methods(types_src: str) -> dict[str, list[str]]:
    out: dict[str, set[str]] = {}
    readers_src = "\n".join(fn_body(read(QBE_P2), "bytes_read_ret_ty", QBE_P2))
    read_suffixes = sorted(set(re.findall(r'"read_(\w+)"', readers_src)))
    arms: list[str] = []
    mm_depth = 0
    for line in fn_body(types_src, "check_method_call", TYPES):
        parsed = _parse_arm_types(line)
        if parsed is not None:
            arms = parsed
            mm_depth = 0
        if arms:
            stripped = line.strip()
            if mm_depth == 0 and re.match(r"match\s+method_name\s*\{", stripped):
                mm_depth = line.count("{") - line.count("}")
            elif mm_depth > 0:
                if mm_depth == 1 and "=>" in line:
                    head = line.split("=>", 1)[0]
                    for mm in re.finditer(r'"(\w+)"', head):
                        for a in arms:
                            out.setdefault(a, set()).add(mm.group(1))
                mm_depth += line.count("{") - line.count("}")
                if mm_depth < 0:
                    mm_depth = 0
            for mm in re.finditer(r'method_name == "(\w+)"', line):
                if "is_imm_bv &&" in line:
                    if "ImmBytesView" in arms:
                        out.setdefault("ImmBytesView", set()).add(mm.group(1))
                else:
                    for a in arms:
                        out.setdefault(a, set()).add(mm.group(1))
            if "bytes_read_ret_ty(method_name)" in line:
                for a in arms:
                    for suffix in read_suffixes:
                        out.setdefault(a, set()).add("read_" + suffix)
            if "Bytes" in arms and "bytes_write_val_ty(method_name)" in line:
                # Mirror bytes_write_reader, independent of the completion list.
                for suffix in read_suffixes:
                    out.setdefault("Bytes", set()).add("write_" + suffix)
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
    arms: list[str] = []
    for line in fn_body(types_src, "tc_builtin_method_names", TYPES):
        parsed = _parse_arm_types(line)
        if parsed is not None:
            arms = parsed
        if arms:
            for mm in re.finditer(r'"(\w+)"', line):
                for a in arms:
                    found.setdefault(a, set()).add(mm.group(1))
    for ty, exp_list in expected.items():
        got = sorted(found.get(ty, set()))
        if got != exp_list:
            missing = sorted(set(exp_list) - set(got))
            extra = sorted(set(got) - set(exp_list))
            raise DocsError(
                f"{TYPES}: `tc_builtin_method_names` drifted for `{ty}` "
                f"(missing={missing}, extra={extra})"
            )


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


def world_builtin_sigs(types_src: str) -> dict[str, tuple[list[str], str]]:
    """`World` builtin -> the Pion types `world_builtin_sig` gives its parameters and its result."""
    out: dict[str, tuple[list[str], str]] = {}
    for line in fn_body(types_src, "world_builtin_sig", TYPES):
        m = re.fullmatch(r'    ("\w+"(?: \| "\w+")*) => Some\(\(\[(.*)\], (.+)\)\)', line)
        if m:
            sig = (ty_args_to_pion(m.group(2)), ty_to_pion(m.group(3)))
            out.update((name, sig) for name in re.findall(r"\w+", m.group(1)))
    if len(out) < 10:
        raise DocsError(f"{TYPES}: signatures of `world_builtin_sig` not found")
    return out


def ty_args_to_pion(inner: str) -> list[str]:
    parts, depth, cur = [], 0, ""
    for ch in inner:
        if ch == "," and depth == 0:
            parts.append(cur)
            cur = ""
            continue
        depth += ch == "("
        depth -= ch == ")"
        cur += ch
    return [ty_to_pion(x) for x in parts + [cur] if x]


def ty_to_pion(t: str) -> str:
    t = t.strip()
    m = re.fullmatch(r"T(\w+?)(?:\((.*)\))?", t)
    if not m:
        raise DocsError(f"{TYPES}: cannot read type `{t}`")
    name, inner = m.group(1), m.group(2)
    return name if inner is None else name + "[" + ", ".join(ty_args_to_pion(inner)) + "]"


def head_outside_code(text: str) -> str:
    """`text` up to its first ` — `, `; `, ` (`, `: ` or ` with `libpionrt`
    that is not inside a `code` span (`test "name" (w : World)` stays whole)."""
    seps = re.compile(r" — |; | \(|: |, with `libpionrt| with `libpionrt")
    in_code = False
    i = 0
    while i < len(text):
        if not in_code and seps.match(text, i):
            return text[:i].strip()
        if text[i] == "`":
            in_code = not in_code
        i += 1
    return text.strip()


def std_summaries(spec: str) -> dict[str, str]:
    """`std/<pkg>` -> the first sentence of its SPEC.md §7 item (continuation lines,
    indented to the item's text, belong to the item), shortened to its head."""
    start = spec.find("\n## " + STD_SECTION + ". ")
    if start < 0:
        raise DocsError(f"{SPEC}: section `## {STD_SECTION}.` (standard library) not found")
    end = spec.find("\n## ", start + 4)
    items: dict[str, str] = {}
    cur = None
    for line in spec[start:end if end > 0 else len(spec)].split("\n"):
        m = re.match(r"^- \*\*`std/(\w+)`\*\*:\s*(.*)$", line)
        if m:
            cur = m.group(1)
            items[cur] = m.group(2)
        elif cur is not None and line.startswith("  ") and not line.lstrip().startswith("- "):
            items[cur] += " " + line.strip()
        else:
            cur = None
    out = {}
    for pkg, text in items.items():
        text = " ".join(text.split())
        m = re.search(r"(?<=[A-Za-z0-9`)])\.(?:\s|$)", text)
        first = text[: m.start()] if m else text
        head = head_outside_code(first)
        if len(head) > 100:
            head = head[:100].rsplit(" ", 1)[0] + " …"
        out[pkg] = head[:1].upper() + head[1:]
    return out


def std_exports(rel_dir: str) -> list[str]:
    names: set[str] = set()
    d = os.path.join(ROOT, rel_dir)
    for fname in sorted(os.listdir(d)):
        if not fname.endswith(".pion") or fname.endswith("_test.pion"):
            continue
        src = read(f"{rel_dir}/{fname}")
        names.update(re.findall(r"^pub (?:(?:unsafe )?fn|(?:val )?struct|enum|trait|const|let|type) ([A-Za-z_]\w*)\b(?!::)", src, flags=re.M))
    return sorted(names)


def std_packages(spec: str) -> list[tuple[str, str, list[str]]]:
    summ = std_summaries(spec)
    out = []
    for pkg in sorted(os.listdir(os.path.join(ROOT, STD))):
        if not os.path.isfile(os.path.join(ROOT, STD, pkg, "pion.toml")):
            continue
        if pkg not in summ:
            raise DocsError(f"{SPEC}: §{STD_SECTION} has no `- **`std/{pkg}`**: ...` item")
        names = std_exports(f"{STD}/{pkg}")
        if not names:
            raise DocsError(f"{STD}/{pkg}: no `pub` names found")
        out.append((pkg, summ[pkg], names))
    stale = sorted(set(summ) - {p for p, _, _ in out})
    if stale:
        raise DocsError(f"{SPEC}: §{STD_SECTION} documents missing std package(s): " + ", ".join(stale))
    return out


def readme_std_line(pkg: str, summary: str) -> str:
    return f"  - `std/{pkg}`: {summary}" + ("" if summary.endswith(("…", ".")) else ".")


def check_readme_std(pkgs: list[tuple[str, str, list[str]]]) -> None:
    """README.md lists the standard library with the summaries `pionc docs std`
    prints, in the same order (one source: SPEC.md §7)."""
    try:
        text = read("README.md")
    except OSError:
        raise DocsError("README.md: not found (its `std/<pkg>` list is checked against SPEC.md §7)")
    got = [l for l in text.split("\n") if re.match(r"^  - `std/\w+`: ", l)]
    want = [readme_std_line(p, s) for p, s, _ in pkgs]
    if got != want:
        missing = [l for l in want if l not in got]
        extra = [l for l in got if l not in want]
        raise DocsError("README.md: the `std/<pkg>` list differs from SPEC.md §7 summaries"
                        + ("; expected: " + " | ".join(missing) if missing else "")
                        + ("; unexpected: " + " | ".join(extra) if extra else "")
                        + ("" if missing or extra else "; same lines, wrong order"))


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
    usage = usage_lines(main_src)
    codes = emitted_codes()
    diag = diag_sections(read(DIAG_MD))
    spec_text = read(SPEC)
    specs = spec_sections(spec_text)
    wsigs = world_builtin_sigs(types_src)
    stdp = std_packages(spec_text)
    check_readme_std(stdp)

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

    # builtins: append the generated method lists (compact identical read_* sets on views/ImmBytes
    # while keeping every exact read_*/write_* name on Bytes searchable and all 4 types drift-checked).
    bytes_reads = {m for m in methods.get("Bytes", []) if m.startswith("read_")}
    covered: set[str] = set()
    for e in entries:
        if e.topic != "builtins":
            continue
        for tok in [e.key] + e.aliases:
            if tok in methods:
                ms = methods[tok]
                if tok != "Bytes" and bytes_reads and bytes_reads.issubset(ms):
                    ms = sorted((set(ms) - bytes_reads) | {"read_*(as Bytes)"})
                e.body.append(f"methods({tok}): " + " ".join(ms))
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

    # world: `world-builtins` lists `name(params) -> Ret | description`, one line per
    # builtin; it becomes one entry per builtin (key = name, title = signature).
    agg = next((e for e in entries if e.topic == "world" and e.key == "world-builtins"), None)
    if agg is None:
        raise DocsError(f"{CURATED}: missing `world` entry `world-builtins`")
    expanded: list[Entry] = []
    for line in clean_body(agg.body):
        m = re.fullmatch(r"(\w+)\((.*)\) -> (.+?) \| (.+)", line.strip())
        if not m:
            raise DocsError(f"{agg.origin}: `{line}` is not `name(params) -> Ret | description`")
        name, params, ret, desc = m.groups()
        if name not in wsigs:
            raise DocsError(f"{agg.origin}: `{name}` is not a `World` builtin (`world_builtin_sig`)")
        first, *rest = params.split(", ")
        if first != "world":
            raise DocsError(f"{agg.origin}: `{name}` must take `world` first")
        if ([p.partition(" : ")[2] for p in rest], ret) != wsigs[name]:
            want = ", ".join(["world"] + wsigs[name][0])
            raise DocsError(f"{agg.origin}: `{name}` is `({want}) -> {wsigs[name][1]}` (`world_builtin_sig`), not `({params}) -> {ret}`")
        expanded.append(Entry("world", name, [], agg.ref, f"{name}({params}) -> {ret}", [desc], agg.origin))
    wb = [e.key for e in expanded]
    missing_wb = sorted(set(wsigs) - set(wb))
    if missing_wb:
        raise DocsError(f"{agg.origin}: no signature for `World` builtin(s): " + ", ".join(missing_wb))
    i = entries.index(agg)
    entries[i:i + 1] = expanded

    # world: append the World-gated builtin list.
    for e in entries:
        if e.topic == "world" and e.key == "World":
            e.body.append("World-gated builtins (first argument `world`): " + " ".join(wb))
            break
    else:
        raise DocsError(f"{CURATED}: missing `world` entry `World`")

    # std: one generated entry per standard-library package.
    if any(e.topic == "std" for e in entries):
        raise DocsError(f"{CURATED}: `std` entries are generated; leave the topic empty")
    for pkg, summary, names in stdp:
        entries.append(Entry("std", pkg, [], "§" + STD_SECTION, summary, ["exports: " + " ".join(names)], f"std/{pkg}"))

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
    # Only elide the summary when @F headers reproduce the exact builtin order.
    signatures = [e for e in expanded if not e.aliases and e.ref == "§4.2" and e.title.startswith(e.key + "(")]
    compact_world = [e.key for e in signatures] == wb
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
        if e in signatures:
            out.append(f"@F {e.title}")
        elif e.topic == "errors" and not e.aliases and e.key.startswith(("E_", "L_")) and (
            e.ref != "-" or not e.title.startswith("§")
        ):
            ref = "" if e.ref == "-" else e.ref + " "
            out.append(f"@{e.key} {ref}{e.title}")
        elif e.topic == "cli" and e.title == "pionc " + e.key:
            out.append(f"@C {e.key} {al} {e.ref}")
        else:
            out.append(f"@E {e.key} {al} {e.ref} {e.title}")
        if compact_world and e.topic == "world" and e.key == "World":
            out.extend(e.body[:-1])
            out.append("@W")
        else:
            out.extend(e.body)
    blob = "\n".join(out)
    if "\r" in blob or "\t" in blob:
        raise DocsError("index text must not contain tabs or carriage returns")
    size = len(blob.encode("utf-8"))
    std_size = 0
    in_std = False
    for line in out:
        if line.startswith("@S "):
            in_std = line == "@S std"
        if in_std:
            std_size += len(line.encode("utf-8")) + 1
    hand_size = size - std_size
    if hand_size > MAX_BYTES:
        raise DocsError(f"embedded index without the std topic is {hand_size} B > {MAX_BYTES} B cap: tighten {CURATED}")
    if std_size > MAX_STD_BYTES:
        raise DocsError(f"generated std topic is {std_size} B > {MAX_STD_BYTES} B cap (SPEC.md §7 summaries and std exports)")
    if size < MIN_BYTES:
        raise DocsError(f"embedded index is only {size} B: an extractor dropped entries")

    pion = [
        "///|",
        "// Generated by scripts/gen-docs-index.py from docs/pionc-docs.md, docs/diagnostics.md,",
        "// compiler/src/core/{types,qbe_p2}.pion and compiler/src/cli/main.pion. Do not edit by hand:",
        "// edit the sources and run `python3 scripts/gen-docs-index.py`.",
        "fn docs_index_text() -> String {",
    ]
    for line in out:
        pion.append("  #|" + line)
    pion.append("}")
    stats = {"bytes": size, "hand_bytes": hand_size, "std_bytes": std_size, "entries": len(ordered), "topics": counts}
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
    summary = (f"{stats['entries']} entries, {stats['bytes']} B index text: {stats['hand_bytes']} B hand-written (cap {MAX_BYTES}), "
               f"{stats['std_bytes']} B std topic (cap {MAX_STD_BYTES}) ({stats['topics']})")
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
