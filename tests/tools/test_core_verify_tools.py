"""Black-box contracts for scripts/verify-forms.el and scripts/declare-audit.el."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
VERIFY_FORMS = ROOT / "scripts/verify-forms.el"
DECLARE_AUDIT = ROOT / "scripts/declare-audit.el"
TEST_AUDIT = ROOT / "scripts/test-audit.py"


def run_emacs_script(script, *args):
    return subprocess.run(
        ["emacs", "--batch", "-Q", "-l", str(script), *args],
        capture_output=True, text=True, timeout=60,
    )


class VerifyFormsToolTest(unittest.TestCase):
    def test_reordered_and_split_files_pass(self):
        with tempfile.TemporaryDirectory(prefix="etaf-vf-") as tmp:
            d = Path(tmp)
            old = d / "old.el"
            new_a = d / "new-a.el"
            new_b = d / "new-b.el"
            old.write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(defconst foo-x 1 \"doc\")\n"
                "(defun foo-a (n) (+ n foo-x))\n"
                "(defun foo-b (n) (* n 2))\n"
                "(provide 'old)\n",
                encoding="utf-8",
            )
            new_a.write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(require 'new-b)\n"
                "(defun foo-b (n) (* n 2))\n"
                "(provide 'new-a)\n",
                encoding="utf-8",
            )
            new_b.write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(defun foo-a (n) (+ n foo-x))\n"
                "(defconst foo-x 1 \"doc\")\n"
                "(provide 'new-b)\n",
                encoding="utf-8",
            )
            res = run_emacs_script(VERIFY_FORMS, "--", str(old), "--", str(new_a), str(new_b))
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("identical definitions (3 forms", res.stdout)

    def test_changed_and_missing_definitions_fail(self):
        with tempfile.TemporaryDirectory(prefix="etaf-vf-") as tmp:
            d = Path(tmp)
            old = d / "old.el"
            new = d / "new.el"
            old.write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(defun foo-a (n) (+ n 1))\n"
                "(defun foo-b (n) (* n 2))\n",
                encoding="utf-8",
            )
            new.write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(defun foo-a (n) (+ n 2))\n"
                "(defun foo-c (n) (- n 1))\n",
                encoding="utf-8",
            )
            res = run_emacs_script(VERIFY_FORMS, str(old), str(new))
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("CHANGED: (defun foo-a)", res.stdout)
            self.assertIn("MISSING: (defun foo-b)", res.stdout)
            self.assertIn("ADDED: (defun foo-c)", res.stdout)


class DeclareAuditToolTest(unittest.TestCase):
    def test_pure_transitive_violation_is_flagged(self):
        with tempfile.TemporaryDirectory(prefix="etaf-da-") as tmp:
            d = Path(tmp)
            sample = d / "sample.el"
            sample.write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(defun helper-dirty (x)\n"
                "  (message \"%S\" x)\n"
                "  x)\n"
                "(defun claim-pure (x)\n"
                "  (declare (pure t) (important-return-value t) (ftype (function (t) t)))\n"
                "  (helper-dirty x))\n",
                encoding="utf-8",
            )
            res = run_emacs_script(DECLARE_AUDIT, str(sample))
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("PURE-VIOLATION: claim-pure", res.stdout)
            self.assertIn("claim-pure -> helper-dirty -> message", res.stdout)

    def test_clean_pure_function_passes(self):
        with tempfile.TemporaryDirectory(prefix="etaf-da-") as tmp:
            d = Path(tmp)
            sample = d / "clean.el"
            sample.write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(defun pure-add (a b)\n"
                "  (declare (pure t) (important-return-value t) (ftype (function (integer integer) integer)))\n"
                "  (+ a b))\n",
                encoding="utf-8",
            )
            res = run_emacs_script(DECLARE_AUDIT, "--fail-on-missing-declare", str(sample))
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("pure=1 irv=1 ftype=1 violations=0", res.stdout)


class TestAuditToolTest(unittest.TestCase):
    def _make_pkg(self, root: Path, test_code: str, cases: list[dict]):
        (root / "tests").mkdir(parents=True)
        (root / "demo-pkg.el").write_text(
            ";;; demo-pkg.el --- Demo -*- lexical-binding: t; -*-\n"
            "(defvar demo-pkg-state nil)\n"
            "(provide 'demo-pkg)\n",
            encoding="utf-8",
        )
        (root / "tests/demo-pkg-tests.el").write_text(test_code, encoding="utf-8")
        import json
        (root / "tests/acceptance.json").write_text(
            json.dumps({"schema": 1, "load_path": [".", "tests"], "support": [], "cases": cases}),
            encoding="utf-8",
        )

    def test_leaks_attributes_leaked_buffer_and_timer(self):
        with tempfile.TemporaryDirectory(prefix="etaf-ta-leak-") as tmp:
            pkg = Path(tmp)
            self._make_pkg(
                pkg,
                ";;; -*- lexical-binding: t; -*-\n"
                "(require 'ert)\n"
                "(require 'demo-pkg)\n"
                "(ert-deftest demo-clean () (should t))\n"
                "(ert-deftest demo-leaker ()\n"
                "  (generate-new-buffer \" *demo-leaked-buf*\")\n"
                "  (run-at-time 60 nil #'ignore)\n"
                "  (should t))\n"
                "(ert-deftest demo-after () (should t))\n",
                [
                    {"name": "demo-clean", "file": "tests/demo-pkg-tests.el", "purpose": "Clean test."},
                    {"name": "demo-leaker", "file": "tests/demo-pkg-tests.el", "purpose": "Leaking test."},
                    {"name": "demo-after", "file": "tests/demo-pkg-tests.el", "purpose": "Clean after leaker."},
                ],
            )
            res = subprocess.run(
                ["python3", str(TEST_AUDIT), "leaks", "--root", str(pkg)],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("LEAK [buffer] demo-leaker:", res.stdout)
            self.assertIn("*demo-leaked-buf*", res.stdout)
            self.assertIn("LEAK [timer] demo-leaker:", res.stdout)
            self.assertNotIn("demo-after:", res.stdout)

    def test_isolation_catches_order_dependent_tests(self):
        with tempfile.TemporaryDirectory(prefix="etaf-ta-iso-") as tmp:
            pkg = Path(tmp)
            self._make_pkg(
                pkg,
                ";;; -*- lexical-binding: t; -*-\n"
                "(require 'ert)\n"
                "(require 'demo-pkg)\n"
                "(ert-deftest demo-setup-global () (setq demo-pkg-state 'ready) (should t))\n"
                "(ert-deftest demo-needs-setup () (should (eq demo-pkg-state 'ready)))\n",
                [
                    {"name": "demo-setup-global", "file": "tests/demo-pkg-tests.el", "purpose": "Sets global."},
                    {"name": "demo-needs-setup", "file": "tests/demo-pkg-tests.el", "purpose": "Depends on order."},
                ],
            )
            res = subprocess.run(
                ["python3", str(TEST_AUDIT), "isolation", "--root", str(pkg), "--rounds", "6", "--seed", "7"],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("ORDER-FAIL: demo-needs-setup", res.stdout)

    def test_preserves_global_print_settings_for_deep_and_wide_prin1(self):
        with tempfile.TemporaryDirectory(prefix="etaf-ta-print-") as tmp:
            pkg = Path(tmp)
            self._make_pkg(
                pkg,
                ";;; -*- lexical-binding: t; -*-\n"
                "(require 'ert)\n"
                "(require 'demo-pkg)\n"
                "(ert-deftest demo-deep-wide-prin1 ()\n"
                "  (let ((deep '(l1 (l2 (l3 (l4 (l5 (l6 leaf)))))))\n"
                "        (wide '(1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16)))\n"
                "    (should (null print-level))\n"
                "    (should (null print-length))\n"
                "    (should (null print-circle))\n"
                "    (should (string-match-p \"leaf\" (prin1-to-string deep)))\n"
                "    (should (string-match-p \"16\" (prin1-to-string wide)))\n"
                "    (should (equal (read (with-temp-buffer\n"
                "                           (prin1 (list deep wide) (current-buffer))\n"
                "                           (buffer-string)))\n"
                "                   (list deep wide)))))\n",
                [
                    {
                        "name": "demo-deep-wide-prin1",
                        "file": "tests/demo-pkg-tests.el",
                        "purpose": "Uses prin1 and prin1-to-string on deeply nested and wide forms.",
                    },
                ],
            )
            iso = subprocess.run(
                ["python3", str(TEST_AUDIT), "isolation", "--root", str(pkg), "--rounds", "1", "--seed", "1"],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(iso.returncode, 0, iso.stdout + iso.stderr)
            self.assertIn("total=1 passed=1 skipped=0 failed=0", iso.stdout)

            leaks = subprocess.run(
                ["python3", str(TEST_AUDIT), "leaks", "--root", str(pkg)],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(leaks.returncode, 0, leaks.stdout + leaks.stderr)
            self.assertIn("total=1 passed=1 skipped=0 failed=0 leaks=0", leaks.stdout)

    def test_ignores_emacs_lazy_string_pixel_width_work_buffer(self):
        with tempfile.TemporaryDirectory(prefix="etaf-ta-spw-") as tmp:
            pkg = Path(tmp)
            self._make_pkg(
                pkg,
                ";;; -*- lexical-binding: t; -*-\n"
                "(require 'ert)\n"
                "(require 'demo-pkg)\n"
                "(ert-deftest demo-spw ()\n"
                "  (get-buffer-create \" *string-pixel-width*\")\n"
                "  (should t))\n",
                [{"name": "demo-spw", "file": "tests/demo-pkg-tests.el", "purpose": "Emacs 29 string-pixel-width buffer."}],
            )
            res = subprocess.run(
                ["python3", str(TEST_AUDIT), "leaks", "--root", str(pkg)],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("leaks=0", res.stdout)

    def test_leaks_reports_failure_condition_on_test_fail(self):
        with tempfile.TemporaryDirectory(prefix="etaf-ta-fail-") as tmp:
            pkg = Path(tmp)
            self._make_pkg(
                pkg,
                ";;; -*- lexical-binding: t; -*-\n"
                "(require 'ert)\n"
                "(require 'demo-pkg)\n"
                "(ert-deftest demo-broken () (should (equal 1 2)))\n",
                [{"name": "demo-broken", "file": "tests/demo-pkg-tests.el", "purpose": "Fails with condition."}],
            )
            res = subprocess.run(
                ["python3", str(TEST_AUDIT), "leaks", "--root", str(pkg)],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("TEST-FAIL: demo-broken", res.stdout)
            self.assertIn("ert-test-failed", res.stdout)


if __name__ == "__main__":
    unittest.main()
