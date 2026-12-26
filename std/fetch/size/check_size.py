#!/usr/bin/env python3
"""`std/fetch` code-size budget (zero dependencies, Python 3.8+).

Builds the probes in this directory with `pionc build --release`, reads
`pionc diag native-size --json` and fails when:

  * the `fetch` package's code bytes exceed the budget in `budget.json` for the
    binary format (`macho64` = macOS ARM64, `elf64` = Linux x86-64), or
  * a function of an optional path is linked into a probe that never turns it
    on (`absent` in `budget.json`): the proxy, redirect, plain-HTTP, stream,
    download and kept-connection code is registered as function values by
    `use_env_proxy` / `set_proxy`, `follow_redirects`, `allow_http`,
    `send_stream`, `download` and `set_keep`, so a program that calls none of
    them links none of it, or
  * a package listed in `no_code_from` contributes anything to a probe but its
    constant initialiser, which the compiler links for every imported package
    (`std/fs` is only reached through `download`).

    python3 std/fetch/size/check_size.py <pionc> [--report]
"""
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))


def measure(pionc, prog, out_dir):
    out = os.path.join(out_dir, "fetch-size-" + prog)
    subprocess.run([pionc, "build", "--release", "-o", out, os.path.join(HERE, prog)], check=True,
                   stdout=subprocess.DEVNULL)
    raw = subprocess.run([pionc, "diag", "native-size", out, "--json", "--top", "100000"], check=True,
                         stdout=subprocess.PIPE).stdout
    d = json.loads(raw)
    pkg = [p for p in d["packages"] if p.get("base_name") == "fetch"]
    syms = [s["name"] for s in d["top_symbols"]]
    by_pkg = {}
    for s in d["top_symbols"]:
        if not s.get("init_consts_body"):
            by_pkg.setdefault(s["pkg"].split("__")[0], []).append(s["name"])
    return d["format"], d["total_bytes"], (pkg[0]["code_bytes"] if pkg else 0), syms, by_pkg


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: check_size.py <pionc> [--report]")
    pionc = sys.argv[1]
    report = "--report" in sys.argv
    budget = json.load(open(os.path.join(HERE, "budget.json")))
    fails = []
    with tempfile.TemporaryDirectory() as tmp:
        for prog, spec in budget["programs"].items():
            fmt, total, code, syms, by_pkg = measure(pionc, prog, tmp)
            cap = spec["fetch_code_bytes"].get(fmt)
            status = "no budget" if cap is None else ("ok" if code <= cap else "OVER")
            print("std/fetch size %-6s %-7s file=%d fetch=%d budget=%s %s" % (prog, fmt, total, code, cap, status))
            if cap is not None and code > cap:
                fails.append("%s: fetch code %d B > budget %d B (%s)" % (prog, code, cap, fmt))
            for frag in spec.get("absent", []):
                hit = [s for s in syms if frag in s]
                if hit:
                    fails.append("%s: links %s although it never turns that path on" % (prog, hit[0]))
            for name in spec.get("no_code_from", []):
                if by_pkg.get(name):
                    fails.append("%s: links %s from std/%s although it never downloads" % (prog, by_pkg[name][0], name))
            for frag in spec.get("present", []):
                if not any(frag in s for s in syms):
                    fails.append("%s: %s missing (the probe no longer exercises that path)" % (prog, frag))
            if report:
                for s in sorted(x for x in syms if "fetch_u_" in x):
                    print("    " + s)
    for f in fails:
        print("FAIL std/fetch size: " + f)
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
