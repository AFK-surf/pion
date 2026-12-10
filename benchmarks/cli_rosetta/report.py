#!/usr/bin/env python3
"""Prints the measurement tables of RESULTS.md from run.py's JSON files.

    python3 benchmarks/cli_rosetta/report.py linux.json macos.json
"""
import json
import sys

# Output is UTF-8 whatever the locale says (a Windows console or pipe
# defaults to cp1252, and a caller decodes this output as UTF-8).
sys.stdout.reconfigure(encoding="utf-8")
sys.stderr.reconfigure(encoding="utf-8")


def kb(n):
    return "%.1f KB" % (n / 1000) if n < 1_000_000 else "%.2f MB" % (n / 1_000_000)


def ms(us):
    return "%.2f" % (us / 1000)


def mib(kib):
    return "%.1f" % (kib / 1024)


def med(st):
    return st.get("median_us", st["mean_us"])


def rss(st):
    m = st.get("median_rss_kib", st["max_rss_kib"])
    return mib(m) + (" (%s)" % mib(st["max_rss_kib"]) if st["max_rss_kib"] - m > 512 else "")


def main():
    runs = [(json.load(open(p, encoding="utf-8")), p) for p in sys.argv[1:]]
    names = list(runs[0][0]["impls"])
    for r, p in runs:
        m = r["machine"]
        print("\n### %s %s (%s)\n" % (m["system"], m["machine"], r["date"]))
        print("| Implementation | Size | Δ vs smallest | `--version` median / min (ms) | `--help` median / min (ms) | syscalls | RSS `--version` median (max) MiB | 100 MiB download, median of 5: RSS (MiB) / s | Build cold / edit / comment (s) | Lines | Deps direct / total | Dynamic deps | glibc floor |")
        print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|")
        # Only rows that passed the behaviour check and were measured count
        # (here and in every summary): a failed row is shown, never compared.
        sizes = [v["size"] for v in r["impls"].values() if "size" in v and v.get("check") == "ok"]
        small = min(sizes) if sizes else 1
        for n in names:
            v = r["impls"].get(n)
            if not v or "skipped" in v:
                print("| %s | skipped: %s |" % (n, (v or {}).get("skipped", "not run")[:80]))
                continue
            if v.get("check") != "ok" or "size" not in v:
                why = v.get("check")
                why = "; ".join(why) if isinstance(why, list) else str(why or "not measured")
                print("| %s | **failed, not measured**: %s |" % (n, why[:200].replace("|", "\\|")))
                continue
            d = v["deps"]
            deps = "%s / %s" % (d.get("direct"), d.get("total", d.get("total_registry"))) if isinstance(d, dict) else d
            if isinstance(d, dict) and "std_packages" in d:
                deps += " (+%d std)" % d["std_packages"]
            dyn = v["dynamic"]["needed"]
            dyn = ", ".join(x.rsplit("/", 1)[-1] for x in dyn) or "none (static)"
            dl = v["download_100mib"]
            print("| %s | %s | ×%.1f | %s / %s | %s / %s | %s | %s | %s / %s | %s / %s / %s | %d | %s | %s | %s |" % (
                n, kb(v["size"]), v["size"] / small,
                ms(med(v["start_version"])), ms(v["start_version"]["min_us"]),
                ms(med(v["start_help"])), ms(v["start_help"]["min_us"]),
                v["syscalls_version"] if v["syscalls_version"] is not None else "–",
                rss(v["start_version"]),
                mib(dl.get("rss_kib", dl.get("max_rss_kib"))), ("%.2f" % dl["seconds"]) if dl["ok"] else "FAILED",
                v["build_cold_s"], v["build_edit_s"], v.get("build_comment_s", "–"), v["loc"], deps, dyn,
                v["dynamic"].get("glibc_floor") or "–"))
        print("\nBuild: cold from an empty build cache; edit = the rebuild after the same one-line source edit in every implementation, the program name in the line `--version` prints (the new output checked); comment = the rebuild after appending a comment line; both from the original built into the warm cache, on a scratch copy of the sources.")
        ident = r.get("identity")
        if ident:
            c = ident["compiler"]
            print("\nMeasured: pionc `%s` (commit %s, sha256 %s); sources at %s." % (
                c["version"], c.get("commit") or "unknown", c["sha256"][:16], ident.get("sources") or "unknown"))
            print("Binary sha256 (first 16 hex digits): " + "; ".join(
                "%s `%s`" % (n, r["impls"][n]["sha256"][:16]) for n in names if "sha256" in r["impls"].get(n, {})) + ".")
        man = [(n, r["impls"][n]["build_manifest_edit_s"]) for n in names if "build_manifest_edit_s" in r["impls"].get(n, {})]
        if man:
            print("\nPion only, not compared across languages: rebuild after changing only the version line of pion.toml (the programs print `pkg_version()`): " +
                  "; ".join("%s %.2f s" % (n, t) for n, t in man) + ".")
        print("\nReference programs (stripped size; start-up median / min ms and RSS median (max) MiB with no arguments, HTTPS ones not run):\n")
        print("| Program | Size | Start-up median / min (ms) | RSS (MiB) |")
        print("|---|---:|---:|---:|")
        for k, s in r["refs"].items():
            st = r.get("ref_start", {}).get(k)
            print("| %s | %s | %s | %s |" % (k, kb(s) if isinstance(s, int) else s[:60],
                                            "%s / %s" % (ms(med(st)), ms(st["min_us"])) if st else "–",
                                            rss(st) if st else "–"))


if __name__ == "__main__":
    main()
