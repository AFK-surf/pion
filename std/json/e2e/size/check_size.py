#!/usr/bin/env python3
"""std/json code-size budget (zero dependencies, Python 3.8+).

Builds the three probes next to this file with `pionc build --release`, reads
`pionc diag native-size --json`, and fails when:

  * the code bytes of the `json` package, or of the probe's own package (where
    the `#derive(Json)` code lands), exceed `budget.json` for the binary format
    and host architecture (`macho64-arm64`, `elf64-x86_64`, `elf64-arm64`;
    other targets only print their numbers), or
  * a probe links a function it must not: `absent` lists name fragments per
    probe (`enc` encodes a `#derive(Json)` struct and must contain no decoder).

Probes: `legacy` (only `stringify` / `parse`, what an existing caller links),
`enc` (an 8-field `#derive(Json)` struct, encode only), `encdec` (the same,
encode and decode). Budgets are the measured bytes plus about 3%; lower them
when a change shrinks std/json.

    python3 std/json/e2e/size/check_size.py <pionc> [--report] [--only <probe>[,<probe>...]]

`--only` builds and checks the named probes alone (Windows: `enc`, the one
whose `absent` list holds there too; `legacy` and `encdec` have no budget for
PE and no `absent` list, so they would only be built).
"""
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
# Probes are built for the host; the same object format has different code
# sizes on different architectures (ELF on x86-64 and on ARM64).
ARCH = {"aarch64": "arm64", "arm64": "arm64", "x86_64": "x86_64", "amd64": "x86_64"}.get(
    platform.machine().lower(), platform.machine().lower())


def measure(pionc, prog, out_dir, env):
    out = os.path.join(out_dir, "json-size-" + prog + (".exe" if os.name == "nt" else ""))
    subprocess.run([pionc, "build", "--release", "-o", out, os.path.join(HERE, prog)], check=True,
                   stdout=subprocess.DEVNULL, env=env)
    res = subprocess.run([pionc, "diag", "native-size", out, "--json", "--top", "100000"],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
    if res.returncode != 0 and b"unsupported executable format" in res.stdout:
        return None  # PE / COFF: `diag native-size` reads ELF64 and Mach-O only
    if res.returncode != 0:
        raise SystemExit("diag native-size failed: " + res.stdout.decode(errors="replace"))
    d = json.loads(res.stdout)
    def code(name):
        pkg = [p for p in d["packages"] if p.get("base_name", p.get("pkg")) == name]
        return pkg[0]["code_bytes"] if pkg else 0
    syms = [s["name"] for s in d["top_symbols"]]
    return d["format"], d["total_bytes"], code("json"), code("size_" + prog), syms


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    pionc = sys.argv[1]
    report = "--report" in sys.argv
    budget = json.load(open(os.path.join(HERE, "budget.json"), encoding="utf-8"))
    only = None
    if "--only" in sys.argv:
        i = sys.argv.index("--only") + 1
        given = sys.argv[i] if i < len(sys.argv) and not sys.argv[i].startswith("--") else ""
        only = [p for p in given.split(",") if p]
    if only is not None:
        unknown = [p for p in only if p not in budget["programs"]]
        if unknown or not only:
            print("FAIL --only: unknown probe(s) %s; known: %s" % (", ".join(unknown) or "(none given)", ", ".join(budget["programs"])))
            sys.exit(2)
    fails = []
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ)
        cas_dir = os.path.join(tmp, "cas")
        env["PION_CACHE_DIR"] = cas_dir
        seed = env.get("PION_E2E_CCVER_SEED", "")
        if not env.get("TOOLCHAINS") and seed and os.path.isdir(seed):
            dst = os.path.join(cas_dir, "ccver")
            files = [os.path.join(seed, n) for n in os.listdir(seed)]
            files = [p for p in files if os.path.isfile(p) and not os.path.islink(p)]
            if files:
                try:
                    os.makedirs(dst, exist_ok=True)
                    for p in files:
                        shutil.copy2(p, os.path.join(dst, os.path.basename(p)))
                except OSError:
                    pass
        for prog, spec in budget["programs"].items():
            if only is not None and prog not in only:
                continue
            m = measure(pionc, prog, tmp, env)
            if m is None:
                print("NOTE: std/json size: %s: binary format not readable by diag native-size, skipped" % prog)
                continue
            fmt, total, code, app, syms = m
            fmt = fmt + "-" + ARCH
            for what, val in (("json_code_bytes", code), ("probe_code_bytes", app)):
                cap = spec[what].get(fmt)
                status = "no budget" if cap is None else ("ok" if val <= cap else "OVER")
                print("%-7s %-8s file=%d %s=%d budget=%s %s" % (prog, fmt, total, what, val, cap, status))
                if cap is not None and val > cap:
                    fails.append("%s: %s %d B > budget %d B (%s)" % (prog, what, val, cap, fmt))
            for frag in spec.get("absent", []):
                hit = [s for s in syms if frag in s]
                if hit:
                    fails.append("%s: links %s, which it never uses" % (prog, hit[0]))
            if report:
                for s in sorted(x for x in syms if "json" in x):
                    print("    " + s)
    for f in fails:
        print("FAIL " + f)
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
