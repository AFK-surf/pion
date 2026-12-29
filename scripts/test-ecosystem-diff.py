#!/usr/bin/env python3
"""Offline unit and CLI tests for scripts/ecosystem-diff.py."""
import collections
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).with_name("ecosystem-diff.py")
spec = importlib.util.spec_from_file_location("ecosystem_diff", SCRIPT)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


def write_exec(path, body):
    path.write_text("#!/usr/bin/env python3\n" + body, encoding="utf-8")
    path.chmod(0o755)


class ParseCheckOutputTests(unittest.TestCase):
    def test_ok_empty(self):
        counts, err = mod.parse_check_output(0, '{"ok": true, "diagnostics": []}', "", "/pkg")
        self.assertEqual(counts, collections.Counter())
        self.assertIsNone(err)

    def test_nonzero_with_diagnostics_normalizes_paths(self):
        out = json.dumps({
            "ok": False,
            "diagnostics": [
                {"code": "E_TYPE", "file": "/pkg/src/main.pion", "line": 12},
                {"code": "E_SEND", "file": "src/lib.pion", "line": 3},
            ],
        })
        counts, err = mod.parse_check_output(1, out, "", "/pkg")
        self.assertIsNone(err)
        self.assertEqual(
            counts,
            collections.Counter({("E_TYPE", "src/main.pion", 12): 1, ("E_SEND", "src/lib.pion", 3): 1}),
        )

    def test_nonzero_empty_diagnostics_is_no_result(self):
        counts, err = mod.parse_check_output(1, '{"diagnostics": []}', "panic: boom\nextra", "/pkg")
        self.assertEqual(counts, collections.Counter())
        self.assertEqual(err, "exit=1 (panic: boom)")

    def test_zero_exit_ok_false_empty_diagnostics_is_no_result(self):
        counts, err = mod.parse_check_output(0, '{"ok": false, "diagnostics": []}', "", "/pkg")
        self.assertEqual(counts, collections.Counter())
        self.assertEqual(err, "ok=false")

    def test_error_json_without_diagnostics_is_no_result(self):
        out = json.dumps({"ok": False, "error": "invalid pion.toml\nline 2"})
        counts, err = mod.parse_check_output(1, out, "", "/pkg")
        self.assertEqual(counts, collections.Counter())
        self.assertEqual(err, "exit=1: invalid pion.toml")

    def test_signal_and_shell_crash_codes_are_no_result(self):
        out = json.dumps({"diagnostics": [{"code": "E_X", "file": "a.pion", "line": 1}]})
        _, err_sig = mod.parse_check_output(-11, out, "segfault", "/pkg")
        self.assertEqual(err_sig, "signal=11 (segfault)")
        _, err_139 = mod.parse_check_output(139, out, "", "/pkg")
        self.assertEqual(err_139, "exit=139")

    def test_invalid_json_and_shapes_are_no_result(self):
        for rc, out, needle in (
            (0, "", "JSONDecodeError"),
            (1, "not json", "exit=1:JSONDecodeError"),
            (0, "[]", "invalid-json"),
            (1, "{}", "exit=1:missing-diagnostics"),
            (0, '{"diagnostics": null}', "missing-diagnostics"),
            (0, '{"diagnostics": "bad"}', "missing-diagnostics"),
            (0, '{"diagnostics": [123]}', "invalid-diagnostics"),
        ):
            with self.subTest(rc=rc, out=out):
                counts, err = mod.parse_check_output(rc, out, "", "/pkg")
                self.assertEqual(counts, collections.Counter())
                self.assertIsNotNone(err)
                self.assertIn(needle, err)


class CheckPackageTests(unittest.TestCase):
    def test_timeout_and_oserror_return_no_result(self):
        with patch.object(mod.subprocess, "run", side_effect=subprocess.TimeoutExpired(["pionc"], 120)):
            counts, err = mod.check_package("pionc", "/pkg", "/src", [], "/cache")
        self.assertEqual(counts, collections.Counter())
        self.assertEqual(err, "TimeoutExpired")

        with patch.object(mod.subprocess, "run", side_effect=OSError(2, "No such file or directory")):
            counts, err = mod.check_package("pionc", "/pkg", "/src", [], "/cache")
        self.assertEqual(counts, collections.Counter())
        self.assertEqual(err, "OSError: No such file or directory")


class SummarizeTests(unittest.TestCase):
    def test_all_ok_and_both_failing_and_gone(self):
        c_old = collections.Counter({("E_OLD", "a.pion", 1): 1})
        got = {
            ("/repo", "/repo/ok_pkg"): {"old": (collections.Counter(), None), "new": (collections.Counter(), None)},
            ("/repo", "/repo/same_pkg"): {"old": (c_old, None), "new": (c_old, None)},
            ("/repo", "/repo/fixed_pkg"): {"old": (c_old, None), "new": (collections.Counter(), None)},
        }
        rows, lines, rc = mod.summarize(got)
        self.assertEqual(rc, 0)
        s = rows["/repo"]
        self.assertEqual((s["n"], s["ok"], s["both_bad"], s["none"], s["add"], s["gone"]), (3, 1, 1, 0, 0, 1))
        self.assertEqual(lines, ["- E_OLD  fixed_pkg/a.pion:1  x1"])

    def test_no_result_not_counted_as_ok_or_both_bad_and_exits_2(self):
        c_new = collections.Counter({("E_NEW", "a.pion", 2): 1})
        got = {
            ("/repo", "/repo/both_to"): {"old": (collections.Counter(), "TimeoutExpired"), "new": (collections.Counter(), "TimeoutExpired")},
            ("/repo", "/repo/old_to"): {"old": (collections.Counter(), "TimeoutExpired"), "new": (c_new, None)},
            ("/repo", "/repo/new_crash"): {"old": (collections.Counter(), None), "new": (collections.Counter(), "exit=1")},
        }
        rows, lines, rc = mod.summarize(got)
        self.assertEqual(rc, 2)
        s = rows["/repo"]
        self.assertEqual((s["n"], s["ok"], s["both_bad"], s["none"], s["add"], s["gone"]), (3, 0, 0, 3, 0, 0))
        self.assertTrue(all(ln.startswith("! NO_RESULT  ") for ln in lines))
        self.assertFalse(any(ln.startswith("+ E_NEW") for ln in lines))

    def test_added_error_exits_1_and_no_result_sorted_first(self):
        c_new = collections.Counter({("E_NEW", "a.pion", 5): 1})
        got = {
            ("/repo", "/repo/reg"): {"old": (collections.Counter(), None), "new": (c_new, None)},
            ("/repo", "/repo/crash"): {"old": (collections.Counter(), None), "new": (collections.Counter(), "exit=1")},
        }
        rows, lines, rc = mod.summarize(got)
        self.assertEqual(rc, 1)
        self.assertEqual((rows["/repo"]["add"], rows["/repo"]["none"]), (1, 1))
        self.assertTrue(lines[0].startswith("! NO_RESULT  crash"))
        self.assertEqual(lines[1], "+ E_NEW  reg/a.pion:5  x1")


class CliTests(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name)
        self.repo = self.root / "repo"
        self.pkg = self.repo / "pkg"
        self.pkg.mkdir(parents=True)
        (self.pkg / "pion.toml").write_text('[package]\nname = "pkg"\n', encoding="utf-8")
        self.src = self.root / "src"
        self.src.mkdir()

    def run_cli(self, old_bin, new_bin):
        return subprocess.run(
            [sys.executable, "-B", str(SCRIPT), "--old", str(old_bin), "--new", str(new_bin), "--src", str(self.src), str(self.repo)],
            capture_output=True,
            text=True,
        )

    def test_clean_exit_0(self):
        ok = self.root / "ok.py"
        write_exec(ok, 'print(\'{"ok": true, "diagnostics": []}\')\n')
        r = self.run_cli(ok, ok)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("| repo | 1 | 1 | 0 | 0 | 0 | 0 |", r.stdout)

    def test_both_empty_nonzero_exit_2(self):
        bad = self.root / "bad.py"
        write_exec(bad, 'import sys\nprint(\'{"diagnostics": []}\')\nsys.exit(1)\n')
        r = self.run_cli(bad, bad)
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn("| repo | 1 | 0 | 0 | 1 | 0 | 0 |", r.stdout)
        self.assertIn("! NO_RESULT  pkg  old=exit=1  new=exit=1", r.stdout)

    def test_manifest_error_json_exit_2(self):
        ok = self.root / "ok.py"
        err = self.root / "err.py"
        write_exec(ok, 'print(\'{"ok": true, "diagnostics": []}\')\n')
        write_exec(err, 'import sys\nprint(\'{"ok": false, "error": "boom"}\')\nsys.exit(1)\n')
        r = self.run_cli(ok, err)
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn("! NO_RESULT  pkg  old=ok  new=exit=1: boom", r.stdout)

    def test_missing_binary_oserror_exit_2(self):
        ok = self.root / "ok.py"
        write_exec(ok, 'print(\'{"ok": true, "diagnostics": []}\')\n')
        r = self.run_cli(ok, self.root / "does-not-exist")
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn("OSError", r.stdout)

    def test_added_diagnostic_exit_1(self):
        ok = self.root / "ok.py"
        reg = self.root / "reg.py"
        write_exec(ok, 'print(\'{"ok": true, "diagnostics": []}\')\n')
        write_exec(
            reg,
            'import sys\n'
            'print(\'{"ok": false, "diagnostics": [{"code": "E_NEW", "file": "main.pion", "line": 9}]}\')\n'
            'sys.exit(1)\n',
        )
        r = self.run_cli(ok, reg)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("| repo | 1 | 0 | 0 | 0 | 1 | 0 |", r.stdout)
        self.assertIn("+ E_NEW  pkg/main.pion:9  x1", r.stdout)


if __name__ == "__main__":
    unittest.main()
