"""Exercise the audit and migration commands against a real workspace."""

import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory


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


if __name__ == "__main__":
    main(sys.argv[1])
