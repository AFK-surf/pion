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
            "guarded": ("check = \"deny\"", "pub unsafe fn raw(x : Int) -> Int { x }\n"),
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
        legacy = root / "legacy"
        deps = command("audit", "--json", "--include-deps", legacy)
        assert {p["name"] for p in deps["packages"]} == {"guarded", "legacy"}, deps
        tests = command("audit", "--json", "--include-tests", legacy)
        assert tests["packages"][0]["status"] == "NEEDS_MIGRATION(4)", tests
        assert packages["legacy"]["extern_decls"]["c_import"] == 1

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


    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        standalone = root / "standalone"
        standalone.mkdir()
        (standalone / "main.pion").write_text("fn zero() -> Int { 0 }\n")
        test_source = standalone / "foo_test.pion"
        pointer_read = "fn read(p : Ptr) -> Int { ptr_read_i32(p, 0L) }\n"
        test_source.write_text(pointer_read)
        fixed = command("lint", "--fix", "--wrap-unsafe", "--json", standalone)
        assert fixed["ok"] and fixed["fixed"] == 1 and not fixed["diagnostics"], fixed
        assert "unsafe { ptr_read_i32(p, 0L) }" in test_source.read_text()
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


if __name__ == "__main__":
    main(sys.argv[1])
