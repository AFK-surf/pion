"""Which CI runs only touch ignored paths, and which std stress loops a change needs.

`on.push.paths-ignore` keeps a `main` push of an ignored-only change from
starting `ci`. pull_request and merge_group runs cannot use a path filter (a
required check of a run that never started stays pending), so their `changes`
job runs this script instead, and ci-macos.yml does the same before its lane.
Both run the BASE commit's copy of this file with the base's
scripts/ci-ignored-paths.txt (`git show <base>:...`), never the candidate's: a
pull request that edits them is judged by the old ones; a base without them
means "everything runs, no stress loops".

  python3 scripts/ci-changes.py decide --base <sha> --list <patterns file> [--head <rev>]
      `git diff --name-only -z <base> <head>` (trees only); prints and appends
      `code_changed=true|false`, `stress_pkgs=<names>`, `qbe_changed=true|false`,
      `win_sensitive=true|false` and `arm64_sensitive=true|false` to $GITHUB_OUTPUT.
      No changed file counts as a code change (fail-safe). stress_pkgs names
      std-os / std-term / std-proc / std-thread when files under std/os/,
      std/term/, std/proc/, std/thread/ changed (scripts/e2e-stress-env.sh). qbe_changed=true when a
      file under vendor/qbe/ changed, or none did (fail-safe): the Linux x86_64
      bootstrap then runs `qbe -K -t arm64_apple` over the whole compiler (K1).
      win_sensitive / arm64_sensitive gate pull-request deferral of the Windows
      and Linux ARM64 jobs to the merge queue when PION_MERGE_QUEUE=on.
  python3 scripts/ci-changes.py check-workflow <ci.yml>
      on.push.paths-ignore lists exactly the patterns of scripts/ci-ignored-paths.txt,
      in order; pull_request and merge_group carry no path filter; every cross-zig
      cache key hashes the same files, ZIG_KEY_INPUTS among them, and the `changes`
      sparse checkout holds every file PION_CACHE_PREFIXES hashes; no Windows job
      calls hashFiles (it would not match `changes`, which runs on Linux).
  python3 scripts/ci-changes.py self-test
"""
import os, re, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LIST = os.path.join(ROOT, "scripts", "ci-ignored-paths.txt")
STRESS = (("std/os/", "std-os"), ("std/term/", "std-term"), ("std/proc/", "std-proc"), ("std/thread/", "std-thread"))
WIN_PREFIXES = (
    "runtime/",
    "vendor/qbe/",
    ".github/workflows/",
    "scripts/ci-",
    "scripts/test-windows",
    "scripts/build-runtime.sh",
    "scripts/check-example-size.sh",
    "benchmarks/example-size.tsv",
)
WIN_TOKEN_RE = re.compile(r"(?:^|[^a-z])(?:win(?:32|64|dows)?|coff|msvc|mingw)(?:[^a-z]|$)")
# Shared csrc/*.[ch] files (including std/ioerr/csrc/pion_ioerr.h, whose dir has
# no *_win.c, and cross-platform .c files such as std/fetch/csrc/sysproxy.c and
# std/fs/csrc/fs_test_barrier.c) and std/*/e2e/*.[ch] files (such as
# std/fs/e2e/map_peer.c and std/thread/e2e/host.c) are compiled or included on
# Windows without necessarily carrying a `win` token; keep pure path matching
# so sparse checkouts and `git show <base>:...` give deterministic results.
SHARED_WIN_C_RE = re.compile(r"(?:(?:^|/)csrc/|^std/[^/]+/e2e/)(.*\.[ch])\Z")
NON_WIN_C_RE = re.compile(
    r"(?:^|[^a-z])(?:linux|posix|unix|darwin|macos|android|ios|bsd|kqueue|epoll)(?:[^a-z]|$)"
)
ARM64_PREFIXES = (
    "runtime/",
    "vendor/qbe/",
    ".github/workflows/",
    "scripts/ci-",
    "scripts/test-linux.sh",
    "scripts/build-runtime.sh",
    "scripts/check-example-size.sh",
    "benchmarks/example-size.tsv",
)
ARM64_TOKENS = ("arm64", "aarch64")


def patterns(path=LIST):
    out = []
    for line in open(path, encoding="utf-8"):
        s = line.strip()
        if s and not s.startswith("#"):
            # GitHub path filters also know `!negation` and `[classes]`; this matcher does
            # not, and reading them literally would skip CI that a push still runs.
            if s.startswith("!") or "[" in s or "]" in s:
                sys.exit("ci-changes: %s: unsupported pattern %r (no `!` negation or `[...]` class)" % (path, s))
            out.append(s)
    if not out:
        sys.exit("ci-changes: %s lists no pattern" % path)
    return out


def glob_re(pat):
    # GitHub filter patterns: `**` any characters, `*` any but `/`, `?` one character.
    rx, i = "", 0
    while i < len(pat):
        if pat.startswith("**", i):
            rx += ".*"
            i += 2
        elif pat[i] == "*":
            rx += "[^/]*"
            i += 1
        elif pat[i] == "?":
            rx += "[^/]"
            i += 1
        else:
            rx += re.escape(pat[i])
            i += 1
    return re.compile(rx + r"\Z", re.S)


def code_changed(paths, pats):
    if not paths:
        return True
    rxs = [glob_re(p) for p in pats]
    return any(not any(r.match(p) for r in rxs) for p in paths)


def qbe_changed(paths):
    return not paths or any(p.startswith("vendor/qbe/") for p in paths)


def win_sensitive(paths):
    if not paths:
        return True
    for p in paths:
        if p.startswith(WIN_PREFIXES):
            return True
        low = p.lower()
        if WIN_TOKEN_RE.search(low):
            return True
        m = SHARED_WIN_C_RE.search(low)
        if m and not NON_WIN_C_RE.search(m.group(1)):
            return True
    return False


def arm64_sensitive(paths):
    if not paths:
        return True
    for p in paths:
        if p.startswith(ARM64_PREFIXES):
            return True
        low = p.lower()
        if any(t in low for t in ARM64_TOKENS):
            return True
    return False


def stress_pkgs(paths):
    return sorted({name for p in paths for pre, name in STRESS if p.startswith(pre)})


def changed(base, head, cwd=None):
    # -z: one NUL-terminated path per file, unquoted, whatever bytes it holds.
    r = subprocess.run(["git", "diff", "--name-only", "--no-renames", "-z", base, head], capture_output=True, cwd=cwd)
    if r.returncode != 0:
        sys.exit("ci-changes: git diff %s %s failed: %s" % (base, head, r.stderr.decode("utf-8", "replace").strip()))
    return [os.fsdecode(p) for p in r.stdout.split(b"\0") if p]


def decide(base, head, lst):
    pats = patterns(lst)  # refuse an unsupported list before anything else
    paths = changed(base, head)
    cc = code_changed(paths, pats)
    for p in paths:
        print("  %s %r" % ("ignored" if not code_changed([p], pats) else "code   ", p))
    lines = ["code_changed=%s" % ("true" if cc else "false"), "stress_pkgs=%s" % " ".join(stress_pkgs(paths)),
             "qbe_changed=%s" % ("true" if qbe_changed(paths) else "false"),
             "win_sensitive=%s" % ("true" if win_sensitive(paths) else "false"),
             "arm64_sensitive=%s" % ("true" if arm64_sensitive(paths) else "false")]
    print("\n".join(lines))
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")


def workflow_filters(text):
    """{event: {key: [items]}} for the path filters under `on:` (indentation-based, the
    layout ci.yml uses: two-space event keys, four-space filter keys, `- 'x'` items)."""
    lines = text.splitlines()
    try:
        start = next(i for i, l in enumerate(lines) if re.match(r"^on:\s*$", l))
    except StopIteration:
        sys.exit("ci-changes: no top-level `on:` block")
    res, ev, key = {}, None, None
    for l in lines[start + 1:]:
        if l and not l[0].isspace() and not l.startswith("#"):
            break
        m = re.match(r"^  ([A-Za-z_]+):", l)
        if m:
            ev, key = m.group(1), None
            res.setdefault(ev, {})
            continue
        m = re.match(r"^    ([A-Za-z_-]+):", l)
        if m and ev:
            key = m.group(1)
            res[ev].setdefault(key, [])
            continue
        m = re.match(r"^\s+-\s+['\"]?([^'\"]+?)['\"]?\s*$", l)
        if m and ev and key:
            res[ev][key].append(m.group(1))
    return res


def required_step_order(text):
    """Errors unless, in the `ci-required` job, the verdict step comes before every other
    step that runs a candidate-tree script (today the benchmark tables check): run first,
    such a script could rewrite scripts/ci-required.py before the verdict reads it."""
    lines = text.splitlines()
    try:
        start = next(i for i, l in enumerate(lines) if l == "  ci-required:")
    except StopIteration:
        return ["no `ci-required` job"]
    end = next((i for i in range(start + 1, len(lines)) if re.match(r"  [A-Za-z0-9_-]+:\s*$", lines[i])), len(lines))
    names = [l.split("- name:", 1)[1].strip() for l in lines[start:end] if l.strip().startswith("- name:")]
    runs = [l for l in lines[start:end] if "python3 scripts/" in l]
    verdict = next((i for i, n in enumerate(names) if n.startswith("Verdict")), None)
    tables = next((i for i, n in enumerate(names) if n.startswith("Benchmark tables")), None)
    errs = []
    if verdict is None:
        errs.append("the `ci-required` job has no `Verdict` step")
    elif tables is not None and tables < verdict:
        errs.append("in `ci-required` the benchmark tables check runs before the verdict: it must come after it")
    if runs and "ci-required.py verdict" not in runs[0]:
        errs.append("in `ci-required` the first python3 script is not the verdict (%s)" % runs[0].strip())
    return errs


WIN_QBE_SPECS = (
    ("windows-x86_64-bootstrap", "qbe-windows-x86_64-", "WIN_QBE", "qbe_windows_x86_64_prefix"),
    ("windows-arm64", "qbe-windows-arm64-", "WIN_ARM64_QBE", "qbe_windows_arm64_prefix"),
)


def _win_qbe_ref(output_name):
    return "${{ needs.changes.outputs.%s }}" % output_name


def windows_key_errors(text):
    """hashFiles(...) on Windows never matches the same call in `changes`, which runs
    on Linux: Git checks text out as CRLF there and the glob order ignores case. So a
    Windows job calls no hashFiles, and it restores and saves its QBE cache under the
    prefix `changes` hashed, emits from its `decide` step and exports as a job output."""
    jobs = dict(re.findall(r"^  ([\w-]+):[ \t]*\n((?:    .*\n|[ \t]*\n|[ \t]*#.*\n)+)", text, re.M))
    errs = []
    for name, job in jobs.items():
        runs_on = re.search(r"^    runs-on:(.*\n(?:      .*\n)*)", job, re.M)
        # A runner picked by an expression (a matrix) counts as Windows if the job names one.
        where = job if runs_on and "${{" in runs_on[1] else runs_on[1] if runs_on else ""
        if "windows" not in where.lower():
            continue
        code = "\n".join(l for l in job.splitlines() if not l.lstrip().startswith("#"))
        if re.search(r"\bhashFiles\s*\(", code, re.I):
            errs.append("Windows job `%s` calls hashFiles: it never matches the hash `changes` computes on Linux "
                        "(CRLF checkout, case-insensitive order); take the prefix from a `changes` output" % name)
    changes = jobs.get("changes", "")
    for job_name, _prefix_head, var_name, output_name in WIN_QBE_SPECS:
        win = jobs.get(job_name, "")
        ref = _win_qbe_ref(output_name)
        if "      %s: ${{ steps.decide.outputs.%s }}\n" % (output_name, output_name) not in changes:
            errs.append("changes does not export its decide step's %s" % output_name)
        if 'echo "%s=$%s" >> "$GITHUB_OUTPUT"\n' % (output_name, var_name) not in changes:
            errs.append("changes does not write %s from PION_CACHE_PREFIXES" % output_name)
        if not re.search(r"^    needs: (?:changes|\[(?:.*[ ,])?changes(?:[ ,].*)?\])$", win, re.M):
            errs.append("%s does not need `changes`, whose QBE prefix its keys use" % job_name)
        uses = {"restore": [], "save": []}
        for step in re.split(r"^      - ", win, flags=re.M)[1:]:
            action = re.search(r"^(?:        )?uses: actions/cache/(restore|save)@", step, re.M)
            key = re.search(r"^          key: (.+)$", step, re.M)
            if action and key and "out/qbe-build" in step:
                uses[action[1]].append(key[1].strip())
        want = [ref + "${{ steps.qbe_key.outputs.h }}"]
        if uses != {"restore": want, "save": want}:
            errs.append("%s must restore and save its QBE cache once each under %s (got %r)" % (job_name, want[0], uses))
    return errs


def windows_prefix_shell_errors(text):
    """Run the shell that writes the Windows QBE prefix outputs (the start of the `decide` step):
    it must emit exactly the qbe-windows lines of PION_CACHE_PREFIXES, and fail without writing
    either output when either line is absent or its hash is empty."""
    m = re.search(r"^        id: decide\n(?:        .*\n)*?        run: \|\n((?:          .*\n)+?)          no_reuse\(\) \{\n", text, re.M)
    if not m:
        return ["cannot find the shell before no_reuse() in the `decide` step of changes"]
    good_x64 = "qbe-windows-x86_64-v1-" + "e" * 64 + "-"
    good_arm64 = "qbe-windows-arm64-v1-" + "d" * 64 + "-"
    other = "qbe-darwin-arm64-v1-" + "c" * 64 + "-"
    want_all = "qbe_windows_x86_64_prefix=%s\nqbe_windows_arm64_prefix=%s\n" % (good_x64, good_arm64)
    errs = []
    for lines, want in (([other, good_x64, good_arm64], want_all),
                        ([other, good_arm64], ""),
                        ([other, good_x64], ""),
                        ([other, good_x64.replace("e" * 64, ""), good_arm64], ""),
                        ([other, good_x64, good_arm64.replace("d" * 64, "")], "")):
        with tempfile.TemporaryDirectory() as td:
            out = os.path.join(td, "out")
            open(out, "w").close()
            r = subprocess.run(["bash", "-e", "-c", m[1]], capture_output=True, text=True, timeout=30,
                               env=dict(os.environ, GITHUB_OUTPUT=out, PION_CACHE_PREFIXES="\n".join(lines) + "\n"))
            got = open(out, encoding="utf-8").read()
        if got != want or (r.returncode == 0) != bool(want):
            errs.append("changes' decide step turns PION_CACHE_PREFIXES %r into %r (exit %d), want %r" % (lines, got, r.returncode, want))
    return errs


def cache_prefix_errors(text, macos_text=""):
    """Compare the literal expressions, including hashFiles arguments and their order.
    Read the same two-space job / step layout as the other workflow checks above."""
    changes = re.search(r"^  changes:\n((?:    .*\n|\n)+)", text, re.M)
    block = re.search(r"^          PION_CACHE_PREFIXES: \|\n((?:            .+\n)+)",
                      changes[1] if changes else "", re.M)
    if not block:
        return ["changes is missing PION_CACHE_PREFIXES"]
    declared = [line.strip() for line in block[1].splitlines()]
    # The Windows jobs name their declared prefixes through `changes` outputs.
    win_qbe_by_ref = {
        _win_qbe_ref(output_name): [p for p in declared if p.startswith(prefix_head)]
        for _job_name, prefix_head, _var_name, output_name in WIN_QBE_SPECS
    }
    producers = []
    suffix = "${{ steps.zigdigest.outputs.d }}"
    qbe_suffix = "${{ steps.qbe_key.outputs.h }}"
    san_suffix = "${{ steps.qbe_san_key.outputs.h }}"
    for src in (text, macos_text):
        for step in re.split(r"^      - ", src, flags=re.M)[1:]:
            if not re.search(r"^(?:        )?uses: actions/cache(?:/save)?@", step, re.M):
                continue
            key = re.search(r"^          key: (.+)$", step, re.M)
            if not key:
                continue
            value = key[1].strip()
            if value.startswith("cross-zig-") and value.endswith(suffix):
                producers.append(value[:-len(suffix)])
            elif value.startswith("qbe-darwin-arm64-") and value.endswith(qbe_suffix):
                producers.append(value[:-len(qbe_suffix)])
            elif value.endswith(qbe_suffix) and value[:-len(qbe_suffix)] in win_qbe_by_ref:
                producers += win_qbe_by_ref[value[:-len(qbe_suffix)]]
            elif value.startswith("qbe-san-linux-") and value.endswith(san_suffix):
                producers.append(value[:-len(san_suffix)])
            elif value.startswith(("wasm-plugin-wasmi-", "msys2-")):
                producers.append(value)
    if (len(producers) != 10 or len(set(producers)) != 10 or sorted(declared) != sorted(producers)
            or sum(p.startswith("cross-zig-") for p in producers) != 2
            or sum(p.startswith("msys2-") for p in producers) != 2
            or sum(p.startswith("qbe-darwin-arm64-") for p in producers) != 1
            or sum(p.startswith("qbe-windows-x86_64-") for p in producers) != 1
            or sum(p.startswith("qbe-windows-arm64-") for p in producers) != 1
            or sum(p.startswith("qbe-san-linux-x86_64-") for p in producers) != 1
            or sum(p.startswith("qbe-san-linux-arm64-") for p in producers) != 1):
        return ["changes.PION_CACHE_PREFIXES must match the two Zig, one wasmi, two MSYS2, three QBE and two sanitized QBE producer keys "
                "(declared %r, produced %r)" % (declared, producers)]
    return zig_key_input_errors(text) + sparse_checkout_errors(changes[1], declared)


def hashed_files(line):
    """The quoted paths of every hashFiles(...) on one line (GitHub expression
    function names are case-insensitive)."""
    return [tuple(re.findall(r"'([^']*)'", m[1])) for m in re.finditer(r"hashFiles\(([^)]*)\)", line, re.I)]


def sparse_checkout_errors(job, declared):
    """`changes` hashes PION_CACHE_PREFIXES from a sparse checkout: a file the
    checkout leaves out hashes as nothing there but as its content in the
    producer jobs, so the prefixes never match and a main push never reuses.
    Every hashed file must be covered by a non-cone pattern (`/a/b` exact,
    `/dir/` a prefix)."""
    m = re.search(r"^          sparse-checkout: \|\n((?:            .+\n)+)", job, re.M)
    if not m or not re.search(r"^          sparse-checkout-cone-mode: false$", job, re.M):
        return ["changes must check out a non-cone sparse-checkout list (it hashes PION_CACHE_PREFIXES from it)"]
    pats = [l.strip().lstrip("/") for l in m[1].splitlines()]

    def covered(path):
        return any(path.startswith(p) if p.endswith("/") else path == p for p in pats)

    files = sorted({f for line in declared for args in hashed_files(line) for f in args})
    missing = [f for f in files if not covered(f)]
    if missing:
        return ["changes' sparse-checkout leaves out %s, which PION_CACHE_PREFIXES hashes: its prefixes "
                "would never match the producers' keys" % ", ".join(missing)]
    return []


# What decides a Zig cross link: the wrapper and driver scripts, the
# cross-toolchain table (cross.pion) and the link line pionc emits, with the
# libraries Zig builds (link_line.pion). A change to any of them must move
# every cross-zig key, or a main push finds the old `full-` entries still warm
# and reuses a queue run whose new links were SKIPPED (PION_CI_ZIG_MISS=skip).
ZIG_KEY_INPUTS = ("scripts/ci-zig-libcache.py", "scripts/ci-cross-zig.sh",
                  "compiler/src/cli/cross.pion", "compiler/src/cli/link_line.pion")


def zig_key_input_errors(text):
    """Every hashFiles(...) on a cross-zig key line (cache keys, restore-keys,
    the `if:` guards, PION_CACHE_PREFIXES) hashes the same list, and that
    list holds every ZIG_KEY_INPUTS path."""
    lists = []
    for line in text.splitlines():
        if "cross-zig-" in line and not line.lstrip().startswith("#"):
            lists += hashed_files(line)
    if not lists:
        return ["no cross-zig key hashes its inputs with hashFiles(...)"]
    errs = []
    if len(set(lists)) != 1:
        errs.append("cross-zig keys hash different file lists: %r" % sorted(set(lists)))
    for args in sorted(set(lists)):
        missing = [p for p in ZIG_KEY_INPUTS if p not in args]
        if missing:
            errs.append("a cross-zig key's hashFiles(%s) misses %s: a change there would reuse a queue run "
                        "whose Zig links were SKIPPED" % (", ".join(args), ", ".join(missing)))
    return errs


def link_line_delegation_errors(workflow_path):
    """Fail closed if native_link.pion stops delegating non-Apple link argv
    construction to link_line.pion (which ZIG_KEY_INPUTS hashes)."""
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(workflow_path))))
    nl_path = os.path.join(root, "compiler", "src", "cli", "native_link.pion")
    ll_path = os.path.join(root, "compiler", "src", "cli", "link_line.pion")
    if not os.path.isfile(nl_path):
        return []
    if not os.path.isfile(ll_path):
        return ["compiler/src/cli/link_line.pion missing while native_link.pion exists"]
    nl = open(nl_path, encoding="utf-8").read()
    errs = []
    if "drv_build_cc_link_argv(" not in nl:
        errs.append("native_link.pion no longer calls drv_build_cc_link_argv() in link_line.pion")
    if "drv_build_shared_link_argv(" not in nl:
        errs.append("native_link.pion no longer calls drv_build_shared_link_argv() in link_line.pion")
    m = re.search(r"fn drv_link_shared_lib\(.*?\n\}", nl, re.S)
    if m and "ld_argv.push(" in m.group(0):
        errs.append("drv_link_shared_lib in native_link.pion appends directly to ld_argv (move to link_line.pion)")
    m2 = re.search(
        r"fn drv_link_objects_to\(.*?if drv_use_direct_apple_ld\(.*?\n  \} else \{\n(.*?)\n  \}\n  if prov_path",
        nl,
        re.S,
    )
    if not m2:
        errs.append("could not locate non-Apple branch of drv_link_objects_to in native_link.pion")
    elif "ld_argv.push(" in m2.group(1):
        errs.append("drv_link_objects_to else branch in native_link.pion appends directly to ld_argv (move to link_line.pion)")
    return errs


def check_workflow(path):
    text = open(path, encoding="utf-8").read()
    macos_path = os.path.join(os.path.dirname(os.path.abspath(path)), "macos-lanes.yml")
    macos_text = open(macos_path, encoding="utf-8").read() if os.path.isfile(macos_path) else ""
    f = workflow_filters(text)
    errs = required_step_order(text) + cache_prefix_errors(text, macos_text) + windows_key_errors(text) + windows_prefix_shell_errors(text) + link_line_delegation_errors(path)
    got = f.get("push", {}).get("paths-ignore")
    if got != patterns():
        errs.append("on.push.paths-ignore of %s must list exactly scripts/ci-ignored-paths.txt, in order "
                    "(got %s)" % (path, got))
    for ev in ("pull_request", "merge_group"):
        if ev not in f:
            errs.append("%s does not trigger on %s" % (path, ev))
        for k in ("paths", "paths-ignore"):
            if k in f.get(ev, {}):
                errs.append("on.%s.%s in %s: a path-filtered pull_request/merge_group run leaves required "
                            "checks pending; the `changes` job decides instead" % (ev, k, path))
    for e in errs:
        print("FAIL: ci-changes: " + e)
    if errs:
        sys.exit(1)
    print("[PASS] ci-changes: %s path filters match scripts/ci-ignored-paths.txt; cache producers match discovery, hash every Zig link input and are in changes' sparse checkout; no Windows job hashes a key; the verdict runs first in ci-required" % path)


def self_test():
    pats = patterns()
    bad = 0
    cases = [
        ([], True),
        (["README.md"], False),
        (["site/index.html", "site/a/b/c.css"], False),
        (["benchmarks/v2/x/y.rs", "AGENTS.md"], False),
        (["README.md", "compiler/src/core/a.pion"], True),
        (["docs/ci-template.md"], False),
        (["docs/cli-guide.md"], True),
        (["benchmarks/README.md.bak"], True),
        (["sub/README.md"], True),
        (["siteX/a"], True),
        (["README.md\nsite/x"], True),  # one path with a newline is not two ignored paths
        # benchmarks/tools/ lists its files: the Linux E2E build bench_measure.c, a new file runs CI.
        (["benchmarks/tools/gen_compile_bench.c"], False),
        (["benchmarks/tools/bench_measure.c"], True),
        (["benchmarks/tools/new_tool.c"], True),
        (["benchmarks/results/x.json", "benchmarks/README.md", "README.md"], False),
        (["benchmarks/go/main.go", "benchmarks/http_service/a/b.rs"], False),
        (["scripts/bench-tables.py"], True),
        # Pure Lean proof paths are covered by formal-proofs.yml; packages used by bootstrap/TV still run CI.
        (["lean/PionLean/Audit.lean", "tests/lean/inputs.lock"], False),
        (["tests/lean/proofs/QbeTv.lean", "tests/lean/models/Qbe.lean", "scripts/test-lean.sh"], False),
        (["tests/lean/algos/src/lib.pion"], True),
    ]
    for paths, want in cases:
        if code_changed(paths, pats) != want:
            bad += 1
            print("FAIL: ci-changes self-test: %r -> %s, want %s" % (paths, not want, want))
    for paths, want in ((["std/os/os.pion"], ["std-os"]), (["std/proc/csrc/p.c", "std/term/e2e/x.sh"], ["std-proc", "std-term"]),
                        (["std/osx/a"], []), (["compiler/src/core/a.pion"], []), (["std/os/a\tb.pion"], ["std-os"])):
        if stress_pkgs(paths) != want:
            bad += 1
            print("FAIL: ci-changes self-test: stress_pkgs(%r) = %s, want %s" % (paths, stress_pkgs(paths), want))
    for paths, want in (([], True), (["vendor/qbe/rega.c"], True), (["README.md", "vendor/qbe/amd64/elf.c"], True),
                        (["compiler/src/core/a.pion"], False), (["vendor/qbex/a.c", "tests/vendor/qbe/x"], False)):
        if qbe_changed(paths) != want:
            bad += 1
            print("FAIL: ci-changes self-test: qbe_changed(%r) = %s, want %s" % (paths, not want, want))
    win_cases = (
        ([], True),
        (["runtime/pion_rt.c"], True),
        (["vendor/qbe/amd64/emit.c"], True),
        ([".github/workflows/ci.yml"], True),
        (["scripts/ci-required.py"], True),
        (["scripts/test-windows.sh"], True),
        (["scripts/build-runtime.sh"], True),
        (["scripts/check-example-size.sh"], True),
        (["benchmarks/example-size.tsv"], True),
        (["std/fs/csrc/fs_win.c"], True),
        (["std/thread/csrc/thread_common.h"], True),
        (["std/ioerr/csrc/pion_ioerr.h"], True),
        (["std/udp/csrc/udp_common.h"], True),
        (["std/fs/csrc/fs_scratch.h"], True),
        (["std/dial/csrc/dial_internal.h"], True),
        (["std/tls/csrc/tls_abi.h"], True),
        (["std/os/e2e/app/csrc/group_common.h"], True),
        (["std/fetch/csrc/sysproxy.c"], True),
        (["std/fs/csrc/fs_test_barrier.c"], True),
        (["std/fs/e2e/map_peer.c"], True),
        (["std/thread/e2e/host.c"], True),
        (["std/ioerr/csrc/ioerr_test_entries.c"], True),
        (["std/fs/csrc/fs_path_ns_test.c"], True),
        (["std/tls/e2e/csrc/fd_flags.c"], True),
        (["std/thread/e2e/pool_host.c"], True),
        (["std/thread/e2e/prof/csrc/early.c"], True),
        (["std/tls/csrc/tls_wake_reg.h"], True),
        (["std/foo/csrc/foo_win_linux.h"], True),
        (["std/foo/csrc/foo_common.H"], True),
        (["std/foo/csrc/foo_shared.C"], True),
        (["std/foo/e2e/foo_shared.C"], True),
        (["std/foo/csrc/foo_linux.c"], False),
        (["std/foo/csrc/foo_linux.h"], False),
        (["std/foo/csrc/foo_posix.h"], False),
        (["std/foo/csrc/foo_unix.c"], False),
        (["std/foo/csrc/foo_ios.h"], False),
        (["std/foo/csrc/foo_bsd.c"], False),
        (["std/foo/csrc/foo_kqueue.c"], False),
        (["std/foo/csrc/foo_epoll.c"], False),
        (["std/foo/csrc/sub/linux/common.h"], False),
        (["std/os/csrc/os_darwin.h"], False),
        (["std/fs/csrc/fs_posix.c"], False),
        (["std/os/e2e/app/csrc/group_posix.c"], False),
        (["std/tls/csrc/tls_macos.c"], False),
        (["std/tls/csrc/tls_android.c"], False),
        (["std/foo/e2e/foo_linux.c"], False),
        (["std/foo/e2e/foo_posix.c"], False),
        (["std/foo/e2e/foo_darwin.c"], False),
        (["std/foo/e2e/foo_macos.c"], False),
        (["std/foo/e2e/foo_unix.c"], False),
        (["examples/common.h"], False),
        (["examples/common.c"], False),
        (["std/foo/my_csrc/common.h"], False),
        (["std/foo/my_e2e/common.c"], False),
        (["std/foo/csrc/common.h\nbar"], False),
        (["std/foo/e2e/common.c\nbar"], False),
        (["tests/e2e/p120_win64_xmm_callee_saved/driver.c"], True),
        (["tests/e2e/p124_arm64_win/driver.c"], True),
        (["compiler/src/core/COFF_emit.pion"], True),
        (["docs/msvc-notes.md"], True),
        (["scripts/mingw-check.sh"], True),
        (["std/os/csrc/os_darwin.c"], False),
        (["compiler/src/core/unwind.pion"], False),
        (["examples/window.pion"], False),
        (["tests/scope_test.pion", "std/fs/e2e/pipe_server.py"], False),
        (["compiler/src/core/types.pion", "std/json/json.pion"], False),
        (["scripts/test-linux.sh", "tests/e2e/p105_arm64_spill_pairs/driver.c"], False),
    )
    for paths, want in win_cases:
        if win_sensitive(paths) != want:
            bad += 1
            print("FAIL: ci-changes self-test: win_sensitive(%r) = %s, want %s" % (paths, not want, want))
    # When the full source tree is present (skipped in sparse checkouts), every
    # std/ C/H file that includes <windows.h> must classify as win_sensitive.
    std_dir = os.path.join(ROOT, "std")
    win_h_checked = 0
    if os.path.isdir(std_dir):
        win_inc_re = re.compile(r'^\s*#\s*include\s*[<"]windows\.h[>"]', re.M | re.I)
        for dirpath, _dirnames, filenames in os.walk(std_dir):
            for fn in sorted(filenames):
                if not fn.lower().endswith((".c", ".h")):
                    continue
                full = os.path.join(dirpath, fn)
                text = open(full, encoding="utf-8", errors="replace").read()
                if not win_inc_re.search(text):
                    continue
                win_h_checked += 1
                rel = os.path.relpath(full, ROOT).replace(os.sep, "/")
                if not win_sensitive([rel]):
                    bad += 1
                    print("FAIL: ci-changes self-test: std file including <windows.h> missed: %r" % (rel,))
    arm64_cases = (
        ([], True),
        (["runtime/pion_rt.c"], True),
        (["vendor/qbe/arm64/isel.c"], True),
        ([".github/workflows/ci.yml"], True),
        (["scripts/ci-changes.py"], True),
        (["scripts/test-linux.sh"], True),
        (["scripts/build-runtime.sh"], True),
        (["scripts/check-example-size.sh"], True),
        (["benchmarks/example-size.tsv"], True),
        (["tests/e2e/p105_arm64_spill_pairs/driver.c"], True),
        (["compiler/src/core/AARCH64_reloc.pion"], True),
        (["compiler/src/core/types.pion", "std/fs/csrc/fs_win.c"], False),
        (["scripts/test-windows.sh", "tests/e2e/p120_win64_xmm_callee_saved/driver.c"], False),
    )
    for paths, want in arm64_cases:
        if arm64_sensitive(paths) != want:
            bad += 1
            print("FAIL: ci-changes self-test: arm64_sensitive(%r) = %s, want %s" % (paths, not want, want))
    # The verdict runs before any other candidate-tree script of `ci-required`.
    job = ("jobs:\n  ci-required:\n    steps:\n      - name: Record job start\n        run: true\n"
           "      - name: %s\n        run: python3 scripts/%s\n      - name: %s\n        run: python3 scripts/%s\n"
           "  other:\n    steps:\n      - run: python3 scripts/x.py\n")
    good = job % ("Verdict (x)", "ci-required.py verdict", "Benchmark tables agree", "bench-tables.py --check")
    bad1 = job % ("Benchmark tables agree", "bench-tables.py --check", "Verdict (x)", "ci-required.py verdict")
    for name, text, want in (("verdict first", good, []), ("tables first", bad1, 2), ("no verdict", "jobs:\n  ci-required:\n    steps:\n      - run: true\n", 1)):
        got = required_step_order(text)
        if (want == [] and got) or (want != [] and len(got) < 1):
            bad += 1
            print("FAIL: ci-changes self-test: step order (%s) -> %s" % (name, got))
    # A version or input change on just one side must not silently skip a cold producer.
    zig_in = ", ".join("'%s'" % p for p in ZIG_KEY_INPUTS)
    zig = ["cross-zig-%s-${{ hashFiles(%s) }}-" % (group, zig_in) for group in ("x64-e2e", "arm64-prep")]
    wasmi = "wasm-plugin-wasmi-${{ hashFiles('lock') }}"
    sparse = "          sparse-checkout-cone-mode: false\n          sparse-checkout: |\n            /scripts/\n" \
        "            /compiler/src/cli/cross.pion\n            /compiler/src/cli/link_line.pion\n            /lock\n" \
        "            /vendor/qbe/\n"
    msys2 = ["msys2-ucrt64-v1-gcc", "msys2-clangarm64-v1-clang"]
    win_x64_ref = _win_qbe_ref("qbe_windows_x86_64_prefix")
    win_arm64_ref = _win_qbe_ref("qbe_windows_arm64_prefix")
    qbe = "qbe-darwin-arm64-v1-${{ hashFiles('vendor/qbe/**', 'scripts/build-qbe.sh', 'scripts/build-qbe-san.sh', 'scripts/macos-version.sh') }}-"
    qbe_win = "qbe-windows-x86_64-v1-${{ hashFiles('vendor/qbe/**', 'scripts/build-qbe.sh', 'scripts/win-arch.sh') }}-"
    qbe_win_arm64 = "qbe-windows-arm64-v1-${{ hashFiles('vendor/qbe/**', 'scripts/build-qbe.sh', 'scripts/win-arch.sh') }}-"
    san = ["qbe-san-linux-" + arch + "-v1-${{ hashFiles('vendor/qbe/**', 'scripts/build-qbe-san.sh') }}-" for arch in ("x86_64", "arm64")]
    wf = "  changes:\n" + sparse + "          PION_CACHE_PREFIXES: |\n" + "".join("            " + p + "\n" for p in zig + [wasmi] + msys2 + [qbe, qbe_win, qbe_win_arm64] + san)
    wf += "  build:\n" + "".join("      - uses: actions/cache/save@v4\n          key: " + p + "${{ steps.zigdigest.outputs.d }}\n" for p in zig)
    wf += "      - uses: actions/cache@v4\n          key: " + wasmi + "\n"
    wf += "".join("      - uses: actions/cache/save@v4\n          key: " + p + "\n" for p in msys2)
    wf += "      - uses: actions/cache/save@v4\n          key: " + win_x64_ref + "${{ steps.qbe_key.outputs.h }}\n"
    wf += "      - uses: actions/cache/save@v4\n          key: " + win_arm64_ref + "${{ steps.qbe_key.outputs.h }}\n"
    wf += "".join("      - uses: actions/cache/save@v4\n          key: " + p + "${{ steps.qbe_san_key.outputs.h }}\n" for p in san)
    macos_wf = "  macos-arm64-bootstrap:\n      - uses: actions/cache/save@v4\n          key: " + qbe + "${{ steps.qbe_key.outputs.h }}\n"
    swapped = zig_in.replace("'scripts/ci-zig-libcache.py', 'scripts/ci-cross-zig.sh'",
                             "'scripts/ci-cross-zig.sh', 'scripts/ci-zig-libcache.py'")
    no_link = zig_in.replace(", 'compiler/src/cli/link_line.pion'", "")
    for sample, m_sample, want_errors in (
            (wf, macos_wf, False),
            (wf.replace(zig_in, swapped, 1), macos_wf, True),
            (wf.replace(zig_in, no_link), macos_wf, True),
            (wf.replace(zig_in, no_link, 1), macos_wf, True),
            (wf.replace("            /compiler/src/cli/link_line.pion\n", ""), macos_wf, True),
            (wf.replace("            /scripts/\n", "            /scripts/ci-cross-zig.sh\n"), macos_wf, True),
            (wf.replace("            /lock\n", ""), macos_wf, True),
            (wf.replace("            /vendor/qbe/\n", ""), macos_wf, True),
            (wf.replace("hashFiles(", "hashfiles(", 1).replace(", 'compiler/src/cli/link_line.pion'", "", 1), macos_wf, True),
            (wf.replace("  build:\n", "  build:\n      # cross-zig-x-${{ hashFiles('a') }}-\n"), macos_wf, False),
            (wf.replace("key: " + wasmi, "key: " + wasmi + "-v2"), macos_wf, True),
            (wf.replace("actions/cache/save@", "actions/cache/restore@", 1), macos_wf, True),
            # An MSYS2 or QBE producer the main-push reuse does not wait for never gets saved.
            (wf.replace("            msys2-ucrt64-v1-gcc\n", ""), macos_wf, True),
            (wf.replace("key: msys2-clangarm64-v1-clang", "key: msys2-clangarm64-v2-clang"), macos_wf, True),
            (wf.replace("      - uses: actions/cache/save@v4\n          key: msys2-ucrt64-v1-gcc\n", ""), macos_wf, True),
            (wf.replace("            " + qbe + "\n", ""), macos_wf, True),
            (wf, "", True),
            (wf, macos_wf.replace("actions/cache/save@", "actions/cache/restore@"), True),
            (wf, macos_wf.replace("v1-", "v2-"), True),
            (wf.replace("            " + qbe_win + "\n", ""), macos_wf, True),
            (wf.replace("      - uses: actions/cache/save@v4\n          key: " + win_x64_ref, "      - uses: actions/cache/restore@v4\n          key: " + win_x64_ref), macos_wf, True),
            (wf.replace("            " + qbe_win_arm64 + "\n", ""), macos_wf, True),
            (wf.replace("      - uses: actions/cache/save@v4\n          key: " + win_arm64_ref, "      - uses: actions/cache/restore@v4\n          key: " + win_arm64_ref), macos_wf, True),
            # The same expression hashed on Windows is another key, whatever its text says.
            (wf.replace("key: " + win_x64_ref, "key: " + qbe_win), macos_wf, True),
            (wf.replace("key: " + win_arm64_ref, "key: " + qbe_win_arm64), macos_wf, True),
            *((wf.replace("            " + p + "\n", ""), macos_wf, True) for p in san),
            *((wf.replace("save@v4\n          key: " + p, "restore@v4\n          key: " + p), macos_wf, True) for p in san),
            *((wf.replace("key: " + p, "key: " + p.replace("v1-", "v2-")), macos_wf, True) for p in san),
            (wf.replace("            " + san[1] + "\n", "            " + san[0] + "\n"), macos_wf, True)):
        if bool(cache_prefix_errors(sample, m_sample)) != want_errors:
            print("FAIL: ci-changes self-test: cache prefix parity %r / %r" % (sample, m_sample))
            bad += 1
    # Windows jobs: no hashFiles, and one prefix from `changes` to each restore and save.
    ref_x64 = "          key: " + win_x64_ref + "${{ steps.qbe_key.outputs.h }}\n"
    ref_arm64 = "          key: " + win_arm64_ref + "${{ steps.qbe_key.outputs.h }}\n"
    cache_x64 = "      - uses: actions/cache/%s@v4\n        with:\n          path: |\n            out/qbe-build\n" + ref_x64
    cache_arm64 = "      - uses: actions/cache/%s@v4\n        with:\n          path: |\n            out/qbe-build\n" + ref_arm64
    win_wf = ("jobs:\n  changes:\n    runs-on: ubuntu-latest\n    outputs:\n"
              "      qbe_windows_x86_64_prefix: ${{ steps.decide.outputs.qbe_windows_x86_64_prefix }}\n"
              "      qbe_windows_arm64_prefix: ${{ steps.decide.outputs.qbe_windows_arm64_prefix }}\n    steps:\n"
              "      - run: |\n          K=${{ hashFiles('a') }}\n"
              '          echo "qbe_windows_x86_64_prefix=$WIN_QBE" >> "$GITHUB_OUTPUT"\n'
              '          echo "qbe_windows_arm64_prefix=$WIN_ARM64_QBE" >> "$GITHUB_OUTPUT"\n\n'
              "  # a comment between jobs\n  windows-x86_64-bootstrap:\n    runs-on: windows-latest\n    needs: [changes]\n    steps:\n"
              + cache_x64 % "restore" + "\n      # hashFiles('x') in a comment is fine\n" + cache_x64 % "save"
              + "  windows-arm64:\n    runs-on: windows-11-arm\n    needs: [changes]\n    steps:\n"
              + cache_arm64 % "restore" + "\n" + cache_arm64 % "save"
              + "  other:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo windows\n")
    hashing = "      - env:\n          K: ${{ hashfiles ('vendor/qbe/**') }}\n        run: true\n"
    win_key_cases = (
        ("good", win_wf, False),
        ("restore hashes", win_wf.replace(ref_x64, "          key: " + qbe_win + "${{ steps.qbe_key.outputs.h }}\n", 1), True),
        ("both hash", win_wf.replace(ref_x64, "          key: " + qbe_win + "${{ steps.qbe_key.outputs.h }}\n"), True),
        ("restore and save differ", win_wf.replace(ref_x64, ref_x64.replace("key: ", "key: x-"), 1), True),
        ("no save", win_wf.replace(cache_x64 % "save", ""), True),
        ("no output", win_wf.replace("      qbe_windows_x86_64_prefix: $", "      other: $"), True),
        ("output not written", win_wf.replace("=$WIN_QBE", "="), True),
        ("no needs", win_wf.replace("    needs: [changes]\n", "", 1), True),
        ("arm64 restore hashes", win_wf.replace(ref_arm64, "          key: " + qbe_win_arm64 + "${{ steps.qbe_key.outputs.h }}\n", 1), True),
        ("arm64 restore and save differ", win_wf.replace(ref_arm64, ref_arm64.replace("key: ", "key: x-"), 1), True),
        ("arm64 no save", win_wf.replace(cache_arm64 % "save", ""), True),
        ("arm64 no output", win_wf.replace("      qbe_windows_arm64_prefix: $", "      other: $"), True),
        ("arm64 output not written", win_wf.replace("=$WIN_ARM64_QBE", "="), True),
        ("arm64 no needs", win_wf.replace("  windows-arm64:\n    runs-on: windows-11-arm\n    needs: [changes]\n", "  windows-arm64:\n    runs-on: windows-11-arm\n"), True),
        ("other Windows job hashes", win_wf + "  win2:\n    runs-on: windows-11-arm\n    steps:\n" + hashing, True),
        ("runner list hashes", win_wf + "  win3:\n    runs-on:\n      - self-hosted\n      - Windows\n    steps:\n" + hashing, True),
        ("matrix hashes", win_wf + "  mx:\n    strategy:\n      matrix:\n        os: [windows-latest]\n"
         "    runs-on: ${{ matrix.os }}\n    steps:\n" + hashing, True),
        ("Linux job hashes", win_wf + "  lx:\n    runs-on: ubuntu-latest\n    steps:\n" + hashing, False))
    for name, text, want_errors in win_key_cases:
        got = windows_key_errors(text)
        if bool(got) != want_errors:
            bad += 1
            print("FAIL: ci-changes self-test: Windows cache keys (%s) -> %s" % (name, got))
    # The emitting shell itself: the first runs as the workflow has it, the others misbehave.
    decide = ("        id: decide\n        env:\n          A: b\n        run: |\n%s%s"
              '          echo "qbe_windows_x86_64_prefix=$WIN_QBE" >> "$GITHUB_OUTPUT"\n'
              '          echo "qbe_windows_arm64_prefix=$WIN_ARM64_QBE" >> "$GITHUB_OUTPUT"\n          no_reuse() {\n')
    grep_x64 = "          WIN_QBE=$(printf '%%s\\n' \"$PION_CACHE_PREFIXES\" | grep -xE 'qbe-%s-v[0-9]+-[0-9a-f]{64}-')%s\n"
    grep_arm64 = "          WIN_ARM64_QBE=$(printf '%%s\\n' \"$PION_CACHE_PREFIXES\" | grep -xE 'qbe-%s-v[0-9]+-[0-9a-f]{64}-')%s\n"
    shell_cases = (("good", decide % (grep_x64 % ("windows-x86_64", ""), grep_arm64 % ("windows-arm64", "")), False),
                   ("x64 miss ignored", decide % (grep_x64 % ("windows-x86_64", " || true"), grep_arm64 % ("windows-arm64", "")), True),
                   ("arm64 miss ignored", decide % (grep_x64 % ("windows-x86_64", ""), grep_arm64 % ("windows-arm64", " || true")), True),
                   ("x64 wrong line", decide % (grep_x64 % ("darwin-arm64", ""), grep_arm64 % ("windows-arm64", "")), True),
                   ("arm64 wrong line", decide % (grep_x64 % ("windows-x86_64", ""), grep_arm64 % ("darwin-arm64", "")), True),
                   ("no step", "", True))
    for name, text, want_errors in shell_cases:
        got = windows_prefix_shell_errors(text)
        if bool(got) != want_errors:
            bad += 1
            print("FAIL: ci-changes self-test: Windows QBE prefix shell (%s) -> %s" % (name, got))
    # link_line_delegation_errors fails closed if link_line.pion disappears or
    # native_link.pion bypasses delegation (missing native_link.pion = sparse checkout).
    with tempfile.TemporaryDirectory() as td:
        wf_fake = os.path.join(td, ".github", "workflows", "ci.yml")
        cli_dir = os.path.join(td, "compiler", "src", "cli")
        os.makedirs(os.path.dirname(wf_fake))
        os.makedirs(cli_dir)
        # sparse checkout (no native_link.pion) -> allowed
        if link_line_delegation_errors(wf_fake):
            bad += 1
            print("FAIL: ci-changes self-test: sparse checkout without native_link.pion rejected")
        nl_ok = (
            "fn drv_link_shared_lib() {\n  drv_build_shared_link_argv()\n}\n"
            "fn drv_link_objects_to() {\n  if drv_use_direct_apple_ld() {\n    ld_argv.push(\"-x\")\n"
            "  } else {\n    drv_build_cc_link_argv()\n  }\n  if prov_path != \"\" {}\n}\n"
        )
        open(os.path.join(cli_dir, "native_link.pion"), "w", encoding="utf-8").write(nl_ok)
        # native_link.pion present, link_line.pion missing -> must fail closed
        if not any("link_line.pion missing" in e for e in link_line_delegation_errors(wf_fake)):
            bad += 1
            print("FAIL: ci-changes self-test: missing link_line.pion was not rejected")
        open(os.path.join(cli_dir, "link_line.pion"), "w", encoding="utf-8").write("")
        if link_line_delegation_errors(wf_fake):
            bad += 1
            print("FAIL: ci-changes self-test: valid delegation rejected")
        open(os.path.join(cli_dir, "native_link.pion"), "w", encoding="utf-8").write(
            nl_ok.replace("drv_build_cc_link_argv()", "ld_argv.push(\"-lfoo\")")
        )
        if not link_line_delegation_errors(wf_fake):
            bad += 1
            print("FAIL: ci-changes self-test: direct ld_argv.push in drv_link_objects_to not rejected")
    # Unsupported GitHub pattern forms are refused, never read literally.
    for pat in ("!site/build.sh", "site/[ab].md", "docs/x]"):
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as f:
            f.write("README.md\n%s\n" % pat)
        r = subprocess.run([sys.executable, os.path.abspath(__file__), "decide", "--base", "0" * 40, "--list", f.name],
                           capture_output=True, text=True)
        os.unlink(f.name)
        if r.returncode == 0 or "unsupported pattern" not in (r.stderr + r.stdout):
            bad += 1
            print("FAIL: ci-changes self-test: pattern %r was not refused" % pat)
    # Real git: every file name comes back as exactly one path (-z), whatever it holds.
    names = [b"plain.txt", b"with space.md", b"tab\there", b"new\nline", "u2028\u2028README.md".encode(), b"std/os/x\ty.pion",
             b"README.md\nsite"]
    if sys.platform.startswith("linux"):
        names.append(b"bad\xffbyte")  # not UTF-8 (APFS refuses such names)
    d = tempfile.mkdtemp()
    try:
        g = lambda *a: subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@e", *a], cwd=d, capture_output=True, check=True)
        g("init", "-q")
        g("commit", "-q", "--allow-empty", "-m", "base")
        base = g("rev-parse", "HEAD").stdout.decode().strip()
        for n in names:
            p = os.path.join(os.fsencode(d), n)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            open(p, "wb").write(b"x")
        g("add", "-A")
        g("commit", "-q", "-m", "files")
        got = sorted(os.fsencode(p) for p in changed(base, "HEAD", cwd=d))
        if got != sorted(names):
            bad += 1
            print("FAIL: ci-changes self-test: git paths %r, want %r" % (got, sorted(names)))
        if not code_changed([os.fsdecode(n) for n in [b"README.md\nsite"]], pats):
            bad += 1
            print("FAIL: ci-changes self-test: 'README.md\\nsite' counted as ignored")
        if stress_pkgs(changed(base, "HEAD", cwd=d)) != ["std-os"]:
            bad += 1
            print("FAIL: ci-changes self-test: std/os file with a tab not seen")
    finally:
        subprocess.run(["rm", "-rf", d])
    good = "on:\n  push:\n    branches: [main]\n    paths-ignore:\n" + "".join("      - '%s'\n" % p for p in pats) + \
        "  pull_request:\n  merge_group:\n\njobs:\n"
    if workflow_filters(good).get("push", {}).get("paths-ignore") != pats:
        bad += 1
        print("FAIL: ci-changes self-test: workflow_filters misread push.paths-ignore")
    bad_wf = good.replace("  pull_request:\n", "  pull_request:\n    paths-ignore:\n      - 'README.md'\n")
    if "paths-ignore" not in workflow_filters(bad_wf).get("pull_request", {}):
        bad += 1
        print("FAIL: ci-changes self-test: pull_request path filter not detected")
    if bad:
        sys.exit(1)
    print("[PASS] ci-changes self-test (%d cases)" % (len(cases) + 5 + 5 + len(win_cases) + win_h_checked + len(arm64_cases) + 3 + 11 + 3 + 2 + len(win_key_cases) + len(shell_cases)))


def main(argv):
    if len(argv) >= 2 and argv[1] == "decide":
        base, head, lst, i = None, "HEAD", None, 2
        while i < len(argv):
            if argv[i] in ("--base", "--head", "--list") and i + 1 < len(argv):
                v = argv[i + 1]
                if argv[i] == "--base":
                    base = v
                elif argv[i] == "--head":
                    head = v
                else:
                    lst = v
                i += 2
            else:
                sys.exit(__doc__)
        if not base or not re.fullmatch(r"[0-9a-f]{40}", base) or not lst:
            sys.exit("ci-changes: decide needs --base <40-hex sha> and --list <file>")
        decide(base, head, lst)
    elif len(argv) == 3 and argv[1] == "check-workflow":
        check_workflow(argv[2])
    elif len(argv) == 2 and argv[1] == "self-test":
        self_test()
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
