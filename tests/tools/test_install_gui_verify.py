#!/usr/bin/env python3
"""Unit tests for scripts/install-gui-verify.py."""
from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "install-gui-verify.py"
SMOKE = ROOT / "scripts" / "install-smoke.el"
EMACS = os.environ.get("EMACS", "emacs")


def load_verifier():
    spec = importlib.util.spec_from_file_location("install_gui_verify", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class InstallGuiVerifyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mod = load_verifier()

    def test_resolve_targets_presets_and_explicit(self):
        daily = self.mod.resolve_targets("daily", None)
        self.assertIn("etaf-ui", daily)
        self.assertIn("etaf-md", daily)
        self.assertNotIn("egfx-browser", daily)
        self.assertEqual(len(daily), len(set(daily)))

        custom = self.mod.resolve_targets("daily", ["etaf-md", "etaf-ncm", "etaf-md"])
        self.assertEqual(custom, ["etaf-md", "etaf-ncm"])

        all_targets = self.mod.resolve_targets("all", None)
        self.assertGreaterEqual(len(all_targets), len(daily))

        with self.assertRaises(ValueError):
            self.mod.resolve_targets("nonexistent-suite", None)

    def test_parse_elpa_archive_contents(self):
        sample = """(1
 (compat . [(30 1 0 0) ((emacs (24 4))) "Emacs Lisp Compatibility Library" tar])
 (posframe . [(1 4 4) ((emacs (26 1))) "Pop a posframe" tar])
 (transient . [(0 8 0) ((emacs (26 1)) (compat (30 0 0 0)) (seq (2 24))) "Transient commands" tar])
 (telega . [(0 8 300) ((emacs (27 1)) (transient (0 5 0))) "Telegram client" tar])
)
"""
        with tempfile.TemporaryDirectory() as tmp:
            ac = Path(tmp) / "archive-contents"
            ac.write_text(sample, encoding="utf-8")
            parsed = self.mod.parse_elpa_archive_contents(ac)
        self.assertEqual(parsed["compat"]["version"], "30.1.0.0")
        self.assertEqual(parsed["telega"]["requirements"], [("emacs", "27.1"), ("transient", "0.5.0")])

    def test_static_dependency_audit_detects_missing_external_archive_capability(self):
        manifest = {
            "schema": 2,
            "packages": [
                {"name": "etaf", "version": "0.3.22", "requirements": [["emacs", "29.1"]]},
                {"name": "etaf-ui", "version": "0.3.19", "requirements": [["emacs", "29.1"], ["etaf", "0.3.22"]]},
                {
                    "name": "etaf-telega",
                    "version": "0.1.14",
                    "requirements": [["emacs", "29.1"], ["etaf", "0.3.20"], ["telega", "0.8.0"]],
                },
            ],
            "catalog": {
                "etaf-ui": {"group": "framework", "capabilities": []},
                # Intentionally omit `gnu' even though telega -> transient -> compat needs GNU ELPA.
                "etaf-telega": {"group": "application", "capabilities": ["melpa"]},
            },
        }
        with tempfile.TemporaryDirectory() as tmp:
            std = Path(tmp)
            for name, content in (
                ("gnu", '(1 (compat . [(30 1 0) ((emacs (24 4))) "compat" tar]))\n'),
                ("nongnu", "(1)\n"),
                (
                    "melpa",
                    '(1 (transient . [(0 8 0) ((emacs (26 1)) (compat (30 0 0))) "t" tar]) '
                    '(telega . [(0 8 300) ((emacs (27 1)) (transient (0 5 0))) "tg" tar]))\n',
                ),
            ):
                (std / name).mkdir()
                (std / name / "archive-contents").write_text(content, encoding="utf-8")

            bad = self.mod.audit_archive_dependencies(manifest, ["etaf-ui", "etaf-telega"], std)
            self.assertFalse(bad["ok"])
            self.assertTrue(any("gnu" in err for err in bad["errors"]))
            # Older pin warning on etaf-telega -> etaf 0.3.20 vs 0.3.22
            self.assertTrue(any("pins older etaf" in w for w in bad["warnings"]))

            manifest["catalog"]["etaf-telega"]["capabilities"] = ["melpa", "gnu"]
            good = self.mod.audit_archive_dependencies(manifest, ["etaf-ui", "etaf-telega"], std)
            self.assertTrue(good["ok"], good["errors"])

    def test_static_dependency_audit_accepts_dual_hosted_external_archive(self):
        manifest = {
            "schema": 2,
            "packages": [
                {"name": "etaf-posframe", "version": "0.3.6", "requirements": [["emacs", "29.1"], ["posframe", "0.9.0"]]},
            ],
            "catalog": {
                "etaf-posframe": {"group": "framework", "capabilities": ["melpa"]},
            },
        }
        with tempfile.TemporaryDirectory() as tmp:
            std = Path(tmp)
            for name, content in (
                ("gnu", '(1 (posframe . [(1 4 4) ((emacs (26 1))) "posframe" tar]))\n'),
                ("nongnu", "(1)\n"),
                ("melpa", '(1 (posframe . [(20260101 0) ((emacs (26 1))) "posframe" tar]))\n'),
            ):
                (std / name).mkdir()
                (std / name / "archive-contents").write_text(content, encoding="utf-8")
            res = self.mod.audit_archive_dependencies(manifest, ["etaf-posframe"], std)
            self.assertTrue(res["ok"], res["errors"])

    def test_scan_gui_compile_diagnostics_filters_third_party_warnings(self):
        log = "\n".join([
            "Compiling file /tmp/elpa/telega-0.8.300/telega-chat.el at Fri Dec 4",
            "telega-chat.el:10:4: Warning: ‘when-let’ is an obsolete macro",
            "Compiling file /tmp/elpa/etaf-md-0.3.19/etaf-md.el at Fri Dec 4",
            "etaf-md.el:42:2: Warning: unused variable ‘foo’",
        ])
        hits = self.mod.scan_gui_compile_diagnostics(log, ["etaf-md", "etaf-telega"])
        self.assertEqual(len(hits), 1)
        self.assertIn("etaf-md.el:42:2", hits[0])

    def test_generate_reports_writes_json_md_html(self):
        with tempfile.TemporaryDirectory() as tmp:
            run_dir = Path(tmp)
            report = {
                "schema": 1,
                "timestamp": "20261204-120000",
                "source": "live",
                "archive_url": "https://etaf.top/packages/",
                "suite": "custom",
                "targets": ["etaf-ui"],
                "output_dir": str(run_dir),
                "elapsed_seconds": 12.3,
                "ok": True,
                "static_deps": {"ok": True, "errors": [], "warnings": [], "targets": []},
                "isolated_deps": {
                    "ok": True,
                    "total": 1,
                    "passed": 1,
                    "failed": 0,
                    "results": [{"target": "etaf-ui", "status": "ok", "seconds": 3.2, "packages": ["etaf-ui"]}],
                },
                "gui_install": {
                    "ok": True,
                    "installed_count": 4,
                    "native_installed": [],
                    "native_failed": [],
                    "etaf_diagnostics": [],
                    "private_command_leaks": [],
                },
                "gui_smoke": {
                    "ok": True,
                    "autoload_ok": True,
                    "autoload_sweep": [{"target": "etaf-ui", "ok": True, "cold": True, "missing": []}],
                    "passed": 1,
                    "skipped": 0,
                    "failed": 0,
                    "targets": [
                        {
                            "target": "etaf-ui",
                            "status": "ok",
                            "buffer_size": 1234,
                            "notes": ["gallery mounted"],
                            "close": {"status": "ok"},
                        }
                    ],
                },
            }
            jp, mp, hp = self.mod.generate_reports(run_dir, report)
            self.assertTrue(jp.is_file() and mp.is_file() and hp.is_file())
            self.assertEqual(json.loads(jp.read_text(encoding="utf-8"))["ok"], True)
            self.assertIn("etaf-ui", mp.read_text(encoding="utf-8"))
            self.assertIn("PASS", hp.read_text(encoding="utf-8"))


@unittest.skipUnless(shutil.which(EMACS), "install-smoke contract tests require Emacs")
class InstallSmokeDoctorContractTests(unittest.TestCase):
    """Verify generic `<target>-doctor' validation in scripts/install-smoke.el."""

    @staticmethod
    def _build_synthetic_archives(base: Path, packages: dict[str, str]) -> tuple[Path, Path]:
        archive = base / "etaf-archive"
        archive.mkdir()
        entries = []
        for name, body in packages.items():
            (archive / f"{name}-1.0.0.el").write_text(
                f";;; {name}.el --- Synthetic fixture -*- lexical-binding: t; -*-\n"
                ";; Version: 1.0.0\n"
                ';; Package-Requires: ((emacs "29.1"))\n'
                f"{body}\n"
                f"(provide '{name})\n"
                f";;; {name}.el ends here\n",
                encoding="utf-8",
            )
            entries.append(f' ({name} . [(1 0 0) ((emacs (29 1))) "{name}" single])')
        (archive / "archive-contents").write_text(
            "(1\n" + "\n".join(entries) + "\n)\n",
            encoding="utf-8",
        )
        std = base / "standard-archives"
        for name in ("gnu", "nongnu", "melpa"):
            (std / name).mkdir(parents=True)
            (std / name / "archive-contents").write_text(
                f'(1 (stub-{name} . [(1 0 0) ((emacs (29 1))) "stub" single]))\n',
                encoding="utf-8",
            )
        return archive, std

    @staticmethod
    def _run_smoke(archive: Path, std: Path, profile: Path, target: str) -> subprocess.CompletedProcess[str]:
        profile.mkdir(parents=True, exist_ok=True)
        env = dict(
            os.environ,
            ETAF_INSTALL_ARCHIVE=str(archive),
            ETAF_INSTALL_STANDARD_ARCHIVES=str(std),
            ETAF_INSTALL_PROFILE=str(profile),
            ETAF_INSTALL_TARGET=target,
            ETAF_INSTALL_DIRECT="1",
        )
        env.pop("EMACSLOADPATH", None)
        return subprocess.run(
            [EMACS, "-Q", "--batch", "-l", str(SMOKE)],
            cwd=str(profile),
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_generic_doctor_contract_accepts_valid_and_excluded_and_rejects_malformed(self):
        packages = {
            "demo-good": (
                '(defun demo-good-doctor () '
                '(list :required (list (list "tool" t "Install tool.")) :optional nil))'
            ),
            "demo-opt-only": (
                '(defun demo-opt-only-doctor () '
                '(list :optional (list (list "opt" nil "Optional remedy."))))'
            ),
            "demo-no-doctor": "",
            "egfx": "(defun egfx-doctor () (list :gpu t))",
            "etaf-install": "(defun etaf-install-doctor (&optional _pkg) (list :ready t))",
            "demo-bad-plist": "(defun demo-bad-plist-doctor () (list :ready t))",
            "demo-bad-section": '(defun demo-bad-section-doctor () (list :required "not-a-list"))',
            "demo-bad-remedy": (
                '(defun demo-bad-remedy-doctor () '
                '(list :required (list (list "tool" t 123))))'
            ),
            "demo-short-fact": (
                '(defun demo-short-fact-doctor () '
                '(list :optional (list (list "tool" t))))'
            ),
        }
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            archive, std = self._build_synthetic_archives(base, packages)

            for target in ("demo-good", "demo-opt-only", "demo-no-doctor", "egfx", "etaf-install"):
                with self.subTest(valid_target=target):
                    proc = self._run_smoke(archive, std, base / f"prof-{target}", target)
                    self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                    payload = json.loads(proc.stdout)
                    self.assertEqual(payload["status"], "ok")
                    self.assertEqual(payload["target"], target)

            bad_cases = (
                ("demo-bad-plist", "must return a plist with :required or :optional"),
                ("demo-bad-section", "section :required must be a list"),
                ("demo-bad-remedy", "returned a malformed fact in :required"),
                ("demo-short-fact", "returned a malformed fact in :optional"),
            )
            for target, expected_err in bad_cases:
                with self.subTest(malformed_target=target):
                    proc = self._run_smoke(archive, std, base / f"prof-{target}", target)
                    self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                    self.assertIn(expected_err, proc.stderr)


if __name__ == "__main__":
    unittest.main()
