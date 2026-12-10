#!/usr/bin/env python3
"""Code and read-only data of a native executable, by package.

`pionc diag native-size --json` attributes code (`.text`) to packages but not
data. This adds the data side from the program's own QBE SSA: every `data`
definition reachable from a function that survived linking (the functions
diag lists) is counted, by its package when its name carries one, else split
evenly over the packages of the live functions that reference it (string
literals are shared). What the SSA does not hold (the C glue's and libc's
data) is reported as the difference to the data sections.

    pionc build --release -o BIN PKG
    pionc build --release --emit-ssa BIN.ssa PKG
    pionc diag native-size --json --top 100000 BIN > BIN.json
    python3 scripts/native-size-by-package.py BIN.ssa BIN.json [--top N]
"""
import collections
import json
import re
import sys

SYM = re.compile(r"\$([A-Za-z_0-9.]+)")
DATA = re.compile(r"data \$([A-Za-z_0-9.]+)\s*=\s*(?:align \d+\s*)?\{(.*)\}")
FUNC = re.compile(r"^(?:export )?function[^$]*\$([A-Za-z_0-9.]+)\(")
ITEM = re.compile(r'\b([bhwlsdz])\s+("(?:[^"\\]|\\.)*"|[^,}]+)')
UNIT = {"b": 1, "h": 2, "w": 4, "l": 8, "s": 4, "d": 8}
DATA_SECTIONS = {".rodata", ".data", ".data.rel.ro", "__TEXT,__const", "__TEXT,__cstring",
                 "__DATA,__data", "__DATA_CONST,__const"}


def item_bytes(body):
    n = 0
    for t, v in ITEM.findall(body):
        v = v.strip()
        if t == "z":
            n += int(v.split()[0])
        elif v.startswith('"'):
            raw = v[1:-1]
            n += len(raw.encode("utf-8").decode("unicode_escape").encode("latin-1", "replace")) if "\\" in raw else len(raw.encode())
        else:
            n += UNIT[t] * max(1, len(re.findall(r"\$[A-Za-z_0-9.]+(?:\s*\+\s*-?\d+)?|-?\d+(?:\.\d+)?", v)))
    return n


def package_of(name):
    """The package a symbol belongs to, as `pionc diag native-size` names it
    (`<name>__<hash>`), so two copies of one package (from two sources) stay
    apart."""
    m = re.search(r"pkg_0L\d+_([a-z_0-9]+?)_u_u([0-9a-f]{8})", name)
    if m:
        return m.group(1).replace("_u", "_") + "__" + m.group(2)
    m = re.search(r"pion_pkg_([a-z_0-9]+?)_(?:fn|m|i32|const|init|wrap)", name)
    return m.group(1) if m else None


def main():
    args = sys.argv[1:]
    top = 15
    if "--top" in args:
        i = args.index("--top")
        top = int(args[i + 1])
        del args[i:i + 2]
    ssa, diag_path = args
    diag = json.load(open(diag_path, encoding="utf-8"))
    live = {s["name"] for s in diag["top_symbols"]}
    size, refs, fn_refs, cur = {}, {}, {}, None
    for line in open(ssa, encoding="utf-8"):
        m = DATA.search(line)
        if m and "data $" in line:
            size[m.group(1)] = item_bytes(m.group(2))
            refs[m.group(1)] = set(SYM.findall(m.group(2)))
            continue
        m = FUNC.match(line)
        if m:
            cur = m.group(1)
            fn_refs[cur] = set()
        elif line.startswith("}"):
            cur = None
        elif cur is not None:
            fn_refs[cur].update(SYM.findall(line))
    owners = collections.defaultdict(set)
    stack = []
    for f in live:
        for s in fn_refs.get(f, ()):
            if s in size:
                owners[s].add(package_of(f) or "other")
                stack.append(s)
    seen = set()
    while stack:
        d = stack.pop()
        if d in seen:
            continue
        seen.add(d)
        for s in refs.get(d, ()):
            if s in size:
                owners[s] |= owners[d]
                stack.append(s)
    data = collections.Counter()
    for d in seen:
        p = package_of(d)
        if p:
            data[p] += size[d]
        else:
            os_ = owners[d] or {"other"}
            for o in os_:
                data[o] += size[d] / len(os_)
    code = {p["pkg"]: p["code_bytes"] for p in diag["packages"]}
    # One row per package; the `__<hash>` suffix is shown only where one
    # package came in twice (from two sources), so the copies are visible.
    keys = set(code) | set(data)
    bases = collections.Counter(k.split("__")[0] for k in keys)
    show = {k: k if bases[k.split("__")[0]] > 1 else k.split("__")[0] for k in keys}
    sections = sum(s["bytes"] for s in diag["sections"] if s["name"] in DATA_SECTIONS)
    print("%s: file %d B, code %d B, data sections %d B (%d B from Pion, %d B from C / libc)" % (
        diag["format"], diag["total_bytes"], diag["text_bytes"], sections, round(sum(data.values())), sections - round(sum(data.values()))))
    total = {k: code.get(k, 0) + data.get(k, 0) for k in set(code) | set(data)}
    print("%-20s %9s %9s %9s" % ("package", "code", "data", "total"))
    for k in sorted(total, key=lambda k: -total[k])[:top]:
        print("%-20s %9d %9.0f %9.0f" % (show[k], code.get(k, 0), data.get(k, 0), total[k]))


if __name__ == "__main__":
    main()
