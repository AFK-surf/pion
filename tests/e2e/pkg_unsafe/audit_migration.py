"""Exercise the audit and migration commands against a real workspace."""

import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import time


def main(pionc):
    def command(*args):
        result = subprocess.run([pionc, *args], capture_output=True, text=True)
        assert result.returncode == 0, (args, result.stdout, result.stderr)
        return json.loads(result.stdout)

    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        fixtures = {
            "forbidden": ("forbid = true", "fn f() -> Int { 0 }\n"),
            "safe": ("", "fn f() -> Int { 0 }\n"),
            "guarded": (
                'check = "deny"',
                'pub unsafe fn raw(x : Int) -> Int { x }\n'
                'fn wrapped() -> Int {\n'
                '  // SAFETY: raw accepts any Int.\n'
                '  unsafe { raw(1) }\n'
                '}\n',
            ),
            "legacy": (
                'check = "warn"',
                'extern "C" fn c_write(fd : Int, data : Ptr, n : Int) -> Int = "write"\n'
                'import "guarded"\n'
                'fn write_it(fd : Int, s : String) -> Int {\n'
                '  if guarded::raw(fd) > 0 {\n'
                '    c_write(fd, s.as_cstr(), 1)\n'
                '  } else {\n'
                '    0\n'
                '  }\n'
                '}\n',
            ),
        }
        (root / "pion.toml").write_text(
            "[workspace]\nmembers = " + json.dumps(list(fixtures)) + "\n"
        )
        for name, (policy, source) in fixtures.items():
            pkg = root / name
            (pkg / "src").mkdir(parents=True)
            manifest = f'[package]\nname = "{name}"\n\n[unsafe]\n{policy}\n'
            if name == "legacy":
                manifest += '\n[dependencies]\nguarded = { path = "../guarded" }\n'
            (pkg / "pion.toml").write_text(manifest)
            (pkg / "src/main.pion").write_text(source)
        (root / "legacy/src/extra_test.pion").write_text(
            'import "guarded"\ntest "extra site" { let _ = guarded::raw(1) }\n'
        )

        ws = command("audit", "--json", "--workspace", root)
        packages = {p["name"]: p for p in ws["packages"]}
        assert {name: p["status"] for name, p in packages.items()} == {
            "forbidden": "FORBID_CLEAN",
            "safe": "ZERO_UNSAFE",
            "guarded": "GUARDED",
            "legacy": "NEEDS_MIGRATION(3)",
        }, ws
        guarded_site, = packages["guarded"]["guarded_ops"]
        assert guarded_site["guard"] == "unsafe_block" and guarded_site["guard_line"] == 4
        assert guarded_site["enclosing"] == "wrapped"
        assert guarded_site["contract"] == "raw accepts any Int."

        legacy = root / "legacy"
        deps = command("audit", "--json", "--include-deps", legacy)
        assert {p["name"] for p in deps["packages"]} == {"guarded", "legacy"}, deps
        tests = command("audit", "--json", "--include-tests", legacy)
        assert tests["packages"][0]["status"] == "NEEDS_MIGRATION(4)", tests
        assert packages["legacy"]["extern_decls"]["c_import"] == 1
        item, = packages["legacy"]["extern_items"]
        assert item["kind"] == "c_import" and item["symbol"] == "c_write", item
        assert item["abi_symbol"] == "write" and item["line"] == 1 and item["col"] > 0, item
        assert 'extern "C" fn c_write(' in item["contract"], item
        assert packages["legacy"]["files"][0]["extern_items"] == [item]

        text = subprocess.check_output([pionc, "audit", legacy], text=True)
        assert "    unguarded " in text and "    extern " in text, text

        migrated = command("lint", "--fix", "--wrap-unsafe", "--json", legacy)
        assert migrated["ok"] and migrated["fixed"] == 3, migrated
        source = (legacy / "src/main.pion").read_text()
        assert "if (unsafe { guarded::raw(fd) }) > 0" in source, source
        assert "unsafe { c_write(fd, s.as_cstr(), 1) }" in source, source
        policy = legacy / "pion.toml"
        policy.write_text(policy.read_text().replace('"warn"', '"deny"'))
        checked = command("check", "--json", "--include-tests", legacy)
        assert checked["ok"] and checked["diagnostics"] == [], checked
        again = command("lint", "--fix", "--wrap-unsafe", "--json", legacy)
        assert again["ok"] and again["fixed"] == 0 and again["diagnostics"] == [], again
        guarded = command("audit", "--json", "--include-tests", legacy)
        assert guarded["packages"][0]["status"] == "GUARDED", guarded
        details = guarded["packages"][0]["guarded_ops"]
        assert len(details) >= 4, details
        assert all(op["guard"] == "unsafe_block" and op["guard_line"] > 0 for op in details), details
        assert any(op["enclosing"] == "write_it" for op in details), details
        text = subprocess.check_output([pionc, "audit", "--include-tests", legacy], text=True)
        assert "    guarded " in text and "    extern " in text, text


    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        standalone = root / "standalone"
        standalone.mkdir()
        (standalone / "main.pion").write_text("fn zero() -> Int { 0 }\n")
        test_source = standalone / "foo_test.pion"
        pointer_read = "fn read() -> Int { ptr_read_i32(ptr_null(), 0L) }\n"
        test_source.write_text(pointer_read)
        fixed = command("lint", "--fix", "--wrap-unsafe", "--json", standalone)
        assert fixed["ok"] and fixed["fixed"] == 1 and not fixed["diagnostics"], fixed
        assert "unsafe { ptr_read_i32(ptr_null(), 0L) }" in test_source.read_text()
        again = command("lint", "--fix", "--wrap-unsafe", "--json", standalone)
        assert again["ok"] and again["fixed"] == 0 and not again["diagnostics"], again

        deny = root / "deny"
        (deny / "src").mkdir(parents=True)
        (deny / "pion.toml").write_text('[package]\nname = "deny"\n\n[unsafe]\ncheck = "deny"\n')
        (deny / "src/main.pion").write_text(pointer_read)
        fixed = command("lint", "--fix", "--wrap-unsafe", "--json", deny)
        assert fixed["ok"] and fixed["fixed"] == 1 and not fixed["diagnostics"], fixed
        checked = command("check", "--json", deny)
        assert checked["ok"] and not checked["diagnostics"], checked
        report = command("audit", "--json", deny)["packages"][0]
        assert report["status"] == "GUARDED" and not report["unguarded_ops"], report

        signature = "fn read(p : Ptr) -> Ptr { p }\n"
        (deny / "src/main.pion").write_text(signature)
        refused = subprocess.run([pionc, "lint", "--fix", "--wrap-unsafe", "--json", deny],
                                 capture_output=True, text=True)
        assert refused.returncode != 0, refused.stdout
        assert "E_UNSAFE_REQUIRED" in refused.stdout, refused.stdout
        assert (deny / "src/main.pion").read_text() == signature

        for policy in ('\n[unsafe]\ncheck = "deny"\n', ""):
            (deny / "pion.toml").write_text('[package]\nname = "deny"\n' + policy)
            report = command("audit", "--json", deny)["packages"][0]
            assert report["status"] == "NEEDS_MIGRATION(1)" and report["unsafe_check"] == "deny", report
            param, = report["unguarded_ops"]
            assert param["kind"] == "pointer_param" and param["symbol"] == "p", report

        (deny / "src/main.pion").write_text(pointer_read)
        report = command("audit", "--json", deny)["packages"][0]
        assert report["status"] == "NEEDS_MIGRATION(1)" and report["unsafe_check"] == "deny", report
        assert report["unguarded_ops"][0]["kind"] == "pointer", report

        extern = 'extern "C" fn raw(x : Int) -> Int\n'
        (deny / "src/main.pion").write_text(extern + "fn f() -> (Int) -> Int { raw }\n")
        report = command("audit", "--json", deny)["packages"][0]
        assert report["status"] == "NEEDS_MIGRATION(1)", report
        assert report["unguarded_ops"][0]["kind"] == "function_value", report

        for source, code in (
            (extern + "fn f() -> (Int) -> Bool { raw }\n", "E_TYPE_MISMATCH"),
            ("#![forbid_unsafe]\n" + pointer_read, "E_UNSAFE_FORBIDDEN"),
            ("unsafe fn raw(x : Int) -> Int { x }\nfn f() -> (Int) -> Int { raw }\n", "E_UNSAFE_FN_VALUE"),
        ):
            (deny / "src/main.pion").write_text(source)
            result = subprocess.run([pionc, "audit", "--json", deny], capture_output=True, text=True)
            assert result.returncode != 0 and code in result.stdout, (code, result.stdout, result.stderr)


def partial_wrap(pionc):
    """`--wrap-unsafe` wraps what it can beside errors it cannot fix."""

    def run(*args):
        result = subprocess.run([pionc, *map(str, args)], capture_output=True, text=True)
        return result.returncode, json.loads(result.stdout), result.stderr

    def wrap(*args):
        return run("lint", "--fix", "--wrap-unsafe", "--json", *args)

    def codes(report, root):
        out = []
        for d in report["diagnostics"]:
            path = Path(d["file"])
            out.append((str(path.relative_to(root)) if path.is_absolute() else d["file"], d["line"], d["code"]))
        return out

    def package(root, name, files, deps=()):
        (root / name / "src").mkdir(parents=True)
        manifest = f'[package]\nname = "{name}"\n'
        if deps:
            manifest += "\n[dependencies]\n" + "".join(f'{d} = {{ path = "../{d}" }}\n' for d in deps)
        (root / name / "pion.toml").write_text(manifest)
        for rel, text in files.items():
            (root / name / "src" / rel).write_text(text)

    def sources(root):
        return {str(p.relative_to(root)): p.read_text() for p in sorted(root.rglob("*.pion"))}

    def expect(root, before, changes):
        """Exactly the named lines changed, each to the given text."""
        want = dict(before)
        for (rel, line), text in changes.items():
            lines = want[rel].split("\n")
            lines[line - 1] = text
            want[rel] = "\n".join(lines)
        assert sources(root) == want, sources(root)

    # Upstream, downstream and unrelated members; hand-only sites and other
    # errors in the same file, package and graph; other fixable lints.
    with TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        (root / "ws").mkdir()
        ws = root / "ws"
        (ws / "pion.toml").write_text('[workspace]\nmembers = ["up", "down", "clean"]\n')
        package(root, "ext", {"lib.pion": (
            "pub unsafe fn ext_raw(x : Int) -> Int { x }\n"
            "pub fn unwrapped() -> Int { ext_raw(1) }\n")})
        package(ws, "up", {
            "lib.pion": (
                "pub unsafe fn raw(x : Int) -> Int { x }\n"
                "pub fn takes(p : Ptr) -> Ptr { p }\n"
                "pub fn calls() -> Int { raw(1) }\n"
                'pub fn wrong() -> Int { "s" }\n'
                "pub fn lints() -> Int { let mut y = 1; y }\n"),
            "other.pion": "fn more() -> Int { raw(raw(2)) }\n",
            "up_test.pion": 'test "t" { let _ = raw(3) }\n',
        })
        package(ws, "down", {"lib.pion": (
            'import "up"\n'
            'import "ext"\n'
            'extern "C" fn c_abs(x : Int) -> Int = "abs"\n'
            "fn value() -> (Int) -> Int { c_abs }\n"
            "fn both() -> Int { up::raw(1) + ext::ext_raw(2) }\n"
            "fn send(c : Channel[Array[Int]], xs : Array[Int]) -> Unit { let _ = c.send(xs); c_abs(1); () }\n"
            "#verify\n"
            "fn swap(mut a : Int, mut b : Int) -> Unit { let t = a; a = b; b = t }\n"
            "fn alias() -> Int { let mut x = c_abs(1); swap(mut x, mut x); x }\n"
            "fn none[T](x : Int) -> Option[T] { None }\n"
            "fn hidden() -> Int { let r = none(c_abs(1)); 0 }\n")}, deps=("up", "ext"))
        (ws / "down/pion.toml").write_text(
            (ws / "down/pion.toml").read_text().replace("../ext", "../../ext"))
        package(ws, "clean", {"lib.pion": "fn f() -> Int { ptr_read_i32(ptr_null(), 0L) }\n"})

        before = sources(root)
        rc, report, _ = wrap("--workspace", ws)
        assert rc != 0 and report["ok"] is False and report["fixed"] == 9, report
        assert sorted(Path(f).relative_to(root).as_posix() for f in report["files"]) == [
            "ws/clean/src/lib.pion", "ws/down/src/lib.pion", "ws/up/src/lib.pion",
            "ws/up/src/other.pion", "ws/up/src/up_test.pion"], report
        left = codes(report, root)
        assert left == [
            ("ext/src/lib.pion", 2, "E_UNSAFE_REQUIRED"),
            ("ws/down/src/lib.pion", 4, "E_UNSAFE_FN_VALUE"),
            ("ws/down/src/lib.pion", 6, "E_NOT_SEND"),
            ("ws/down/src/lib.pion", 9, "E_VERIFY_ALIASING"),
            # Hidden behind the missing `unsafe` until line 11 was wrapped.
            ("ws/down/src/lib.pion", 11, "E_MISSING_TYPE"),
            ("ws/up/src/lib.pion", 2, "E_UNSAFE_REQUIRED"),
            ("ws/up/src/lib.pion", 4, "E_TYPE_MISMATCH"),
        ], left
        expect(root, before, {
            ("ws/up/src/lib.pion", 3): "pub fn calls() -> Int { unsafe { raw(1) } }",
            ("ws/up/src/other.pion", 1): "fn more() -> Int { unsafe { raw(raw(2)) } }",
            ("ws/up/src/up_test.pion", 1): 'test "t" { let _ = unsafe { raw(3) } }',
            ("ws/down/src/lib.pion", 5): "fn both() -> Int { unsafe { up::raw(1) } + unsafe { ext::ext_raw(2) } }",
            ("ws/down/src/lib.pion", 6): (
                "fn send(c : Channel[Array[Int]], xs : Array[Int]) -> Unit "
                "{ let _ = c.send(xs); unsafe { c_abs(1) }; () }"),
            ("ws/down/src/lib.pion", 9): (
                "fn alias() -> Int { let mut x = unsafe { c_abs(1) }; swap(mut x, mut x); x }"),
            ("ws/down/src/lib.pion", 11): "fn hidden() -> Int { let r = none(unsafe { c_abs(1) }); 0 }",
            ("ws/clean/src/lib.pion", 1): "fn f() -> Int { unsafe { ptr_read_i32(ptr_null(), 0L) } }",
        })
        done = sources(root)
        rc, again, _ = wrap("--workspace", ws)
        assert rc != 0 and again["ok"] is False and again["fixed"] == 0 and again["files"] == [], again
        assert again["diagnostics"] == report["diagnostics"] and sources(root) == done, again
        text = subprocess.run([pionc, "lint", "--fix", "--wrap-unsafe", "--workspace", ws],
                              capture_output=True, text=True)
        assert text.returncode != 0 and json.loads(text.stdout) == again, text.stdout
        assert text.stderr == "wrapped 0 operation(s) in 0 file(s); 7 error(s) left to fix by hand\n", text.stderr

        # A syntax error anywhere in the graph writes nothing.
        for rel in ("ws/up/src/lib.pion", "ws/up/src/up_test.pion", "ext/src/lib.pion"):
            for name, content in before.items():
                (root / name).write_text(content)
            (root / rel).write_text(before[rel] + "fn broken( -> Int { 0 }\n")
            broken = sources(root)
            rc, report, _ = wrap("--workspace", ws)
            assert rc != 0 and report["ok"] is False and report["fixed"] == 0 and report["files"] == [], report
            assert "E_PARSE" in {d["code"] for d in report["diagnostics"]}, report
            assert sources(root) == broken

    # Only the migration's own edits: other machine-fixable lints stay as they
    # are, and a clean result does not report them.
    with TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        package(root, "p", {"main.pion": (
            "unsafe fn raw(x : Int) -> Int { x }\n"
            "fn f() -> Int { let mut y = raw(1); y }\n")})
        before = sources(root)
        rc, report, _ = wrap(root / "p")
        assert rc == 0 and report["ok"] and report["fixed"] == 1 and report["diagnostics"] == [], report
        expect(root, before, {("p/src/main.pion", 2): "fn f() -> Int { let mut y = unsafe { raw(1) }; y }"})
        rc, report, _ = run("lint", "--fix", "--json", root / "p")
        assert rc == 0 and report["fixed"] == 1 and "let y =" in sources(root)["p/src/main.pion"], report
        done = sources(root)
        refused = subprocess.run(
            [pionc, "lint", "--fix", "--wrap-unsafe", "--rule", "L_DEBUG_ASSERT_IN_TEST", "--json", root / "p"],
            capture_output=True, text=True)
        assert refused.returncode != 0 and "cannot be combined with --rule" in refused.stdout, refused
        assert sources(root) == done

    # Places where an unsafe block is itself an error stay for hand work and do
    # not hold back the rest; the same without a manifest.
    with TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        verify = (
            "unsafe fn raw(x : Int) -> Int { x }\n"
            "#verify\n"
            "fn pure(x : Int) -> Int { raw(x) }\n"
            "fn ok(x : Int) -> Int { raw(x) }\n")
        package(root, "p", {
            "main.pion": verify,
            "forbid.pion": "#![forbid_unsafe]\nfn g() -> Int { ptr_read_i32(ptr_null(), 0L) }\n",
        })
        (root / "bare").mkdir()
        (root / "bare/main.pion").write_text(verify)
        (root / "bare/a_test.pion").write_text('test "t" { let _ = raw("s"); let _ = raw(1) }\n')
        before = sources(root)
        rc, report, _ = wrap(root / "p")
        assert rc != 0 and report["fixed"] == 1, report
        assert codes(report, root) == [
            ("p/src/forbid.pion", 2, "E_UNSAFE_FORBIDDEN"),
            ("p/src/main.pion", 3, "E_UNSAFE_REQUIRED"),
            ("p/src/main.pion", 3, "E_VERIFY_UNSUPPORTED")], report
        rc, report, _ = wrap(root / "bare")
        assert rc != 0 and report["fixed"] == 3, report
        assert codes(report, root) == [
            ("bare/a_test.pion", 1, "E_TYPE_MISMATCH"),
            ("bare/main.pion", 3, "E_UNSAFE_REQUIRED"),
            ("bare/main.pion", 3, "E_VERIFY_UNSUPPORTED")], report
        ok = "fn ok(x : Int) -> Int { unsafe { raw(x) } }"
        expect(root, before, {
            ("p/src/main.pion", 4): ok,
            ("bare/main.pion", 4): ok,
            ("bare/a_test.pion", 1): 'test "t" { let _ = unsafe { raw("s") }; let _ = unsafe { raw(1) } }',
        })
        # Each closure argument of an unsafe call takes a round, however many.
        (root / "bare/a_test.pion").unlink()
        call = "0"
        for _ in range(18):
            call = "each(fn() { " + call + " })"
        (root / "bare/main.pion").write_text(
            "unsafe fn each(f : () -> Int) -> Int { f() }\nfn deep() -> Int { " + call + " }\n")
        for fixed, files in ((18, 1), (0, 0)):
            text = subprocess.run([pionc, "lint", "--fix", "--wrap-unsafe", root / "bare"],
                                  capture_output=True, text=True)
            report = json.loads(text.stdout)
            assert report["fixed"] == fixed and report["ok"] and report["diagnostics"] == [], report
            assert text.stderr == (
                f"wrapped {fixed} operation(s) in {files} file(s); 0 error(s) left to fix by hand\n"), text.stderr
        (root / "bare/main.pion").write_text(verify + "fn broken( -> Int { 0 }\n")
        broken = sources(root)
        rc, report, _ = wrap(root / "bare")
        assert rc != 0 and report["fixed"] == 0 and report["files"] == [] and sources(root) == broken, report

    # A test file can change what a name in production code means, so production
    # sites come from the check without tests; with and without a manifest.
    unsafe_raw = "unsafe fn raw(x : Int) -> Int { x }\n"
    safe_raw = "fn raw(x : Int) -> Int { x }\n"
    use = "fn f() -> Int { raw(1) }\n"
    wrapped = "fn f() -> Int { unsafe { raw(1) } }\n"
    for main_text, test_text, fixed, main_after, kinds in (
        (use, unsafe_raw, 0, use, {"E_TYPE_MISMATCH", "E_UNSAFE_REQUIRED"}),
        (safe_raw + use, unsafe_raw, 0, safe_raw + use, {"E_DUP_DEF", "E_UNSAFE_REQUIRED"}),
        (unsafe_raw + use, safe_raw, 1, unsafe_raw + wrapped, {"E_DUP_DEF"}),
        (unsafe_raw, 'test "t" { let _ = raw(1) }\n', 1, unsafe_raw, set()),
    ):
        with TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            package(root, "p", {"main.pion": main_text, "a_test.pion": test_text})
            (root / "bare").mkdir()
            (root / "bare/main.pion").write_text(main_text)
            (root / "bare/a_test.pion").write_text(test_text)
            for target, main_file in ((root / "p", "p/src/main.pion"), (root / "bare", "bare/main.pion")):
                rc, report, _ = wrap(target)
                assert report["fixed"] == fixed and (rc == 0) == (not kinds), report
                assert {d["code"] for d in report["diagnostics"]} == kinds, report
                assert sources(root)[main_file] == main_after, sources(root)

    # An element that calls an unsafe component, wrapped as JSX needs it.
    with TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        package(root, "p", {"main.pion": (
            "unsafe fn raw(p : Int = 0, x : Int = 0, children? : (Int) -> Unit) -> Int { p }\n"
            "fn box(p : Int = 0, children? : (Int) -> Unit) -> Int { p }\n"
            "fn one() -> Int { <raw /> }\n"
            "fn head() -> Int { if <raw p={1} /> > 0 { 1 } else { 2 } }\n"
            "fn child() -> Int { <box><raw /><><raw /></>{ <raw />; () }</box> }\n"
            "fn deep() -> Int { <raw><raw x={raw(1)}></raw></raw> }\n"
            "fn under() -> Int { if <box><raw /></box> > 0 { 1 } else { 2 } }\n"
            "fn both() -> Int { match <raw><raw /></raw> { _ => 1 } }\n")})
        before = sources(root)
        rc, report, _ = wrap(root / "p")
        assert rc == 0 and report["ok"] and report["fixed"] == 10 and report["diagnostics"] == [], report
        expect(root, before, {
            ("p/src/main.pion", 3): "fn one() -> Int { unsafe { <raw /> } }",
            ("p/src/main.pion", 4): "fn head() -> Int { if (unsafe { <raw p={1} /> }) > 0 { 1 } else { 2 } }",
            ("p/src/main.pion", 5): (
                "fn child() -> Int { <box>{ unsafe { <raw /> } }<>{ unsafe { <raw /> } }</>"
                "{ unsafe { <raw /> }; () }</box> }"),
            ("p/src/main.pion", 6): (
                "fn deep() -> Int { unsafe { <raw>{ unsafe { <raw x={raw(1)}></raw> } }</raw> } }"),
            # In a head, a child still gets braces, never parentheses.
            ("p/src/main.pion", 7): (
                "fn under() -> Int { if <box>{ unsafe { <raw /> } }</box> > 0 { 1 } else { 2 } }"),
            ("p/src/main.pion", 8): (
                "fn both() -> Int { match (unsafe { <raw>{ unsafe { <raw /> } }</raw> }) { _ => 1 } }"),
        })

    # Edits that would add an error are refused: the source is one level below
    # the parser's nesting limit, and an unsafe block goes past it.
    with TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        package(root, "p", {
            "deep.pion": "fn deep() -> Int { " + "same(" * 253 + "raw(1)" + ")" * 253 + " }\n",
            "main.pion": unsafe_raw + "fn same(x : Int) -> Int { x }\n" + use})
        before = sources(root)
        rc, report, _ = run("check", "--json", root / "p")
        assert {d["code"] for d in report["diagnostics"]} == {"E_UNSAFE_REQUIRED"}, report
        rc, report, _ = wrap(root / "p")
        assert rc != 0 and report["ok"] is False and report["fixed"] == 0 and report["files"] == [], report
        assert "wrapping would add an error, so no file was changed" in report.get("error", ""), report
        assert "E_PARSE" in report["error"] and "deep.pion:1:" in report["error"], report
        assert sources(root) == before


def safe_writes(pionc):
    """What `--wrap-unsafe` must not write, count twice or leave out."""

    pionc = os.path.abspath(pionc)
    raw = "unsafe fn raw(x : Int) -> Int { x }\n"
    use = "fn f() -> Int { raw(1) }\n"
    wrapped = "fn f() -> Int { unsafe { raw(1) } }\n"

    def wrap(files, manifest="", targets=None, flags=(), setup=None):
        """Runs on package `p` (or bare files), returning its new sources too."""
        with TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            if manifest is not None:
                files = {"pion.toml": '[package]\nname = "p"\n' + manifest, **files}
            for rel, text in files.items():
                (root / rel).parent.mkdir(parents=True, exist_ok=True)
                (root / rel).write_text(text)
            if setup:
                setup(root)
            result = subprocess.run(
                [pionc, "lint", "--fix", "--wrap-unsafe", "--json", *flags, *(targets or ["."])],
                cwd=root, capture_output=True, text=True)
            report = json.loads(result.stdout)
            assert (result.returncode == 0) == report["ok"], report
            return report, {rel: (root / rel).read_text() for rel in files}

    def codes(report):
        return [(d["line"], d["code"]) for d in report["diagnostics"]]

    def untouched(files, code, **kw):
        report, after = wrap(files, **kw)
        assert not report["ok"] and report["fixed"] == 0 and report["files"] == [], report
        assert code in {d["code"] for d in report["diagnostics"]}, report
        assert {rel: after[rel] for rel in files} == files, after

    # A block around an argument does not make the receiver look aliased, and an
    # older error never makes room for the same one on another line.
    send = "fn f(c : Channel[Array[Int]]) -> Unit {{\n  let xs = [1]\n  {}\n  let _ = c.send(move xs)\n  ()\n}}\n"
    for before, after in (
        ("xs.push(raw(2))", "xs.push(unsafe { raw(2) })"),
        ("let _ = xs[raw(0)]", "let _ = xs[unsafe { raw(0) }]"),
    ):
        report, out = wrap({"src/a.pion": raw + send.format(before)})
        assert report["ok"] and report["fixed"] == 1, report
        assert out["src/a.pion"] == raw + send.format(after), out
    param = "fn g(move xs : Array[Int], n : Int = {}, c : Channel[Array[Int]]) -> Unit {{ let _ = c.send(move xs); let _ = n }}\n"
    report, _ = wrap({"src/a.pion": raw + param.format("unsafe { raw(1) }") + use})
    assert report["ok"] and report["fixed"] == 1, report
    report, out = wrap({"src/a.pion": (
        'extern "C" fn c_abs(x : Int) -> Int = "abs"\n'
        "unsafe fn pick(x : Int) -> (Int) -> Int { fn(y : Int) -> Int { x + y } }\n"
        "fn f(c : Channel[Array[(Int) -> Int]]) -> Unit {\n"
        "  let xs : Array[(Int) -> Int] = []\n"
        "  xs.push(pick(1))\n"
        "  let _ = c.send(move xs)\n"
        "  ()\n"
        "}\n"
        "fn g(c : Channel[Array[(Int) -> Int]]) -> Unit {\n"
        "  let xs = [c_abs]\n"
        "  let _ = xs\n"
        "  let _ = c.send(move xs)\n"
        "  ()\n"
        "}\n")})
    assert report["fixed"] == 1 and codes(report) == [(10, "E_UNSAFE_FN_VALUE"), (12, "E_NOT_SEND")], report
    assert "  xs.push(unsafe { pick(1) })\n" in out["src/a.pion"], out

    # An error about an operation on its own line is at the start of the block
    # after the edit: the same error, not an added one.
    lines = "fn take(s : String) -> Int {{ 1 }}\nfn s(x : String) -> Int {{\n  take({})\n}}\n"
    report, out = wrap({"src/a.pion": lines.format("x\n    .as_cstr()")})
    assert report["fixed"] == 1 and codes(report) == [(3, "E_TYPE_MISMATCH")], report
    assert out["src/a.pion"] == lines.format("unsafe { x\n    .as_cstr() }"), out

    # `#verify` is a property of the body, not of its name.
    report, out = wrap({"src/a.pion": raw + (
        "struct S { x : Int }\n"
        "trait T1 { fn run(self) -> Int }\n"
        "trait T2 { fn run(self) -> Int }\n"
        "impl T1 for S {\n"
        "  #verify\n"
        "  fn run(self) -> Int { raw(self.x) }\n"
        "}\n"
        "impl T2 for S {\n"
        "  fn run(self) -> Int { raw(self.x) }\n"
        "}\n"
        "fn S::run(self : S) -> Int { raw(self.x) }\n")})
    assert report["fixed"] == 2, report
    assert codes(report) == [(7, "E_UNSAFE_REQUIRED"), (7, "E_VERIFY_UNSUPPORTED")], report
    assert out["src/a.pion"].count("unsafe { raw(self.x) }") == 2, out

    # A file of another target is read too: in the package and in a dependency.
    here = {"src/a.pion": raw + use}
    broken = "fn broken( -> Int { 0 }\n"
    other = '[targets]\n"src/b.pion" = ["wasm32"]\n'
    native = {"flags": ("--target", "amd64_sysv")}
    untouched({**here, "src/b.pion": broken}, "E_PARSE", manifest=other, **native)
    untouched({**here, "src/b_test.pion": broken}, "E_PARSE", manifest=other.replace("b.pion", "b_test.pion"), **native)
    untouched({"src/a.pion": raw + use + "fn g() -> Int { \"s\" }\n", "src/b.pion": broken}, "E_PARSE",
              manifest=other, **native)
    dep = {"d/pion.toml": '[package]\nname = "d"\n' + other, "d/src/a.pion": "pub fn d() -> Int { 0 }\n"}
    path_dep = '[dependencies]\nd = { path = "d" }\n'
    untouched({**here, **dep, "d/src/b.pion": broken}, "E_PARSE", manifest=path_dep, **native)
    good = {**here, **dep, "d/src/b.pion": "pub fn e() -> Int { 0 }\n"}
    report, _ = wrap(good, manifest=path_dep, **native)
    assert report["ok"] and report["fixed"] == 1, report
    if os.name != "nt" and os.geteuid() != 0:
        def lock(rel):
            return lambda root: (root / rel).chmod(0o000)

        for rel, files, manifest in (
            ("src/b.pion", {**here, "src/b.pion": use}, other), ("d/src/b.pion", good, path_dep)):
            with TemporaryDirectory() as tmp:
                root = Path(tmp)
                for name, text in {**files, "pion.toml": '[package]\nname = "p"\n' + manifest}.items():
                    (root / name).parent.mkdir(parents=True, exist_ok=True)
                    (root / name).write_text(text)
                lock(rel)(root)
                result = subprocess.run(
                    [pionc, "lint", "--fix", "--wrap-unsafe", "--json", *native["flags"], root],
                    capture_output=True, text=True)
                report = json.loads(result.stdout)
                assert result.returncode != 0 and report["fixed"] == 0, report
                assert "failed to read" in report["error"] and "b.pion" in report["error"], report
                assert (root / "src/a.pion").read_text() == raw + use

    # An embedded file that cannot be read stops the run, a missing version does not.
    embed = 'let DATA : String = include_str("data.txt")\n'
    untouched({"src/a.pion": embed + raw + use}, "E_EMBED_NOT_FOUND")
    untouched({"a.pion": embed + raw + use}, "E_EMBED_NOT_FOUND", manifest=None)
    untouched({"src/a.pion": embed.replace("data.txt", "dir") + raw + use}, "E_EMBED_NOT_FILE",
              setup=lambda root: (root / "src/dir").mkdir())
    untouched({**here, "d/pion.toml": '[package]\nname = "d"\n', "d/src/a.pion": embed}, "E_EMBED_NOT_FOUND",
              manifest=path_dep)
    report, _ = wrap({"src/a.pion": embed + raw + use, "src/data.txt": "x"})
    assert report["ok"] and report["fixed"] == 1, report
    report, _ = wrap({"a.pion": "let V : String = pkg_version()\n" + embed + raw + use, "data.txt": "x"}, manifest=None)
    assert report["fixed"] == 1 and codes(report) == [(1, "E_EMBED_NO_VERSION")], report

    # One file named twice is checked and edited once.
    bare = {"a.pion": raw + use}
    for targets in (["a.pion", "./a.pion"], [".", "a.pion"], ["a.pion", "."]):
        report, out = wrap(bare, manifest=None, targets=targets)
        assert report["ok"] and report["fixed"] == 1 and len(report["files"]) == 1, (targets, report)
        assert out["a.pion"] == raw + wrapped, out
    if os.name != "nt":
        for targets in (["link.pion", "a.pion"], ["a.pion", "link.pion"]):
            report, out = wrap(bare, manifest=None, targets=targets,
                               setup=lambda root: (root / "link.pion").symlink_to("a.pion"))
            assert report["ok"] and report["fixed"] == 1 and report["files"] == ["a.pion"], (targets, report)
            assert out["a.pion"] == raw + wrapped, out


def embed_race(pionc):
    """An embedded file that changes before the commit stops the write."""
    import fcntl

    def holds(pid, path):
        try:
            return any(os.path.realpath(f"/proc/{pid}/fd/{fd}") == path for fd in os.listdir(f"/proc/{pid}/fd"))
        except OSError:
            return False

    source = (
        'let DATA : String = include_str("data.txt")\n'
        "unsafe fn raw(x : Int) -> Int { x }\n"
        "fn f() -> Int { raw(1) }\n")
    for owner, after in (("p", "new"), ("p", None), ("p", "old"), ("d", "new"), ("d", "old")):
        with TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            for name, text in (("p", source if owner == "p" else source.split("\n", 1)[1]),
                               ("d", 'pub let DATA : String = include_str("data.txt")\n')):
                (root / name / "src").mkdir(parents=True)
                (root / name / "src/a.pion").write_text(text)
                (root / name / "src/data.txt").write_text("old")
                (root / name / "pion.toml").write_text(f'[package]\nname = "{name}"\n')
            (root / "p/pion.toml").write_text('[package]\nname = "p"\n[dependencies]\nd = { path = "../d" }\n')
            before = (root / "p/src/a.pion").read_text()
            cache = root / "cache"
            cache.mkdir()
            env = {**os.environ, "PION_CACHE_DIR": str(cache)}
            # `d` is then a cache hit, whose files are only known from its record.
            subprocess.run([pionc, "check", "--json", root / "d"], env=env, check=True, capture_output=True)
            lock_path = str(cache / "lint-fix.lock")
            with open(lock_path, "w") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                proc = subprocess.Popen([pionc, "lint", "--fix", "--wrap-unsafe", "--json", root / "p"],
                                        env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                deadline = time.monotonic() + 30
                while not holds(proc.pid, lock_path):
                    assert proc.poll() is None and time.monotonic() < deadline, proc.communicate()
                    time.sleep(0.005)
                data = root / owner / "src/data.txt"
                data.unlink()
                if after is not None:
                    data.write_text(after)
                fcntl.flock(lock, fcntl.LOCK_UN)
                out, err = proc.communicate(timeout=30)
            report = json.loads(out)
            text = (root / "p/src/a.pion").read_text()
            if after == "old":
                assert report["ok"] and report["fixed"] == 1 and text != before, (owner, after, report, err)
            else:
                assert not report["ok"] and report["fixed"] == 0 and text == before, (owner, after, report, err)
                assert "embedded file changed on disk" in report["error"], report


if __name__ == "__main__":
    main(sys.argv[1])
    partial_wrap(sys.argv[1])
    safe_writes(sys.argv[1])
    if sys.platform == "linux":
        embed_race(sys.argv[1])
