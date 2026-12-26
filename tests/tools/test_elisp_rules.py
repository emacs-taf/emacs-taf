"""Unit tests for scripts/check-elisp-rules.py and scripts/check-keyboard-a11y.py."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


RULES = _load("check_elisp_rules", "scripts/check-elisp-rules.py")
A11Y = _load("check_keyboard_a11y", "scripts/check-keyboard-a11y.py")


class ElispRulesTests(unittest.TestCase):
    def test_lexical_binding_required(self):
        bad = ";;; demo.el --- Demo\n(defun demo () t)\n"
        self.assertTrue(RULES.check_lexical_binding("lisp/demo.el", bad))
        good = ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n(defun demo () t)\n"
        self.assertEqual([], RULES.check_lexical_binding("lisp/demo.el", good))

    def test_view_font_size_rejected_in_apps(self):
        bad = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun demo-view ()\n"
            "  (etaf-view (text :font-size 1.4 \"Hi\")))\n"
        )
        errs = RULES.check_runtime_ast("apps/demo/lisp/demo-views.el", bad, is_app_or_game=True)
        self.assertTrue(any("view-font-size" in msg for _, _, msg in errs))

        # Allowed with explicit opt-out comment or outside views (data plist).
        good = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun demo-opts () (list :font-size 'medium))\n"
            "(defun demo-view ()\n"
            "  (etaf-view\n"
            "    ;; font-size-allow: hero clock\n"
            "    (text :font-size 2.0 \"12:00\")))\n"
        )
        self.assertEqual([], RULES.check_runtime_ast("apps/demo/lisp/demo-views.el", good, is_app_or_game=True))

    def test_app_open_requires_explicit_mode_line(self):
        bad = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun demo-open ()\n"
            "  (etaf-app-open \"*Demo*\" (demo-view) :state nil))\n"
        )
        errs = RULES.check_runtime_ast("apps/demo/lisp/demo-app.el", bad, is_app_or_game=True)
        self.assertTrue(any("app-open-mode-line" in msg for _, _, msg in errs))

        good = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun demo-open ()\n"
            "  (etaf-app-open \"*Demo*\" (demo-view) :mode-line t))\n"
        )
        self.assertEqual([], RULES.check_runtime_ast("apps/demo/lisp/demo-app.el", good, is_app_or_game=True))

    def test_display_graphic_p_rejected_in_etaf_apps(self):
        bad = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun demo-icon () (if (display-graphic-p) \"A\" \"B\"))\n"
        )
        errs = RULES.check_runtime_ast(
            "apps/demo/lisp/demo-views.el", bad, is_app_or_game=True, is_etaf_app_or_game=True
        )
        self.assertTrue(any("display-capabilities" in msg for _, _, msg in errs))

        # Non-ETAF apps (e.g. egfx-browser) are exempt.
        native_ok = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun native-icon () (if (display-graphic-p) \"A\" \"B\"))\n"
        )
        self.assertEqual(
            [],
            RULES.check_runtime_ast(
                "apps/native/lisp/native-app.el", native_ok, is_app_or_game=True, is_etaf_app_or_game=False
            ),
        )

    def test_emulation_keymap_and_cg_rejected(self):
        bad = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(setq emulation-mode-map-alists nil)\n"
            "(defun demo-v () (etaf-view (box :keys '((\"C-g\" #'ignore \"Quit\")))))\n"
        )
        errs = RULES.check_runtime_ast("apps/demo/lisp/demo-app.el", bad, is_app_or_game=True)
        rules_hit = {msg.split("]")[0].lstrip("[") for _, _, msg in errs}
        self.assertIn("no-emulation-keymap", rules_hit)
        self.assertIn("no-cg-in-keys", rules_hit)

    def test_face_attribute_4arg_bug_rejected(self):
        bad = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun etaf-f (frame) (face-attribute 'default :background nil frame))\n"
        )
        errs = RULES.check_runtime_ast("core/packages/etaf/lisp/x.el", bad)
        self.assertTrue(any("face-attribute-4arg" in msg for _, _, msg in errs))

        good = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun etaf-f (frame)\n"
            "  (list (face-attribute 'default :background frame)\n"
            "        (face-attribute 'default :family nil t)))\n"
        )
        self.assertEqual([], RULES.check_runtime_ast("core/packages/etaf/lisp/x.el", good))

    def test_cl_defstruct_conc_name_nil_generic_slot_rejected(self):
        bad = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(cl-defstruct (demo-rec (:conc-name nil)) keymap bindings)\n"
        )
        errs = RULES.check_runtime_ast("core/packages/etaf/lisp/x.el", bad)
        self.assertTrue(any("cl-defstruct-generic-slot" in msg for _, _, msg in errs))

        good = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(cl-defstruct demo-rec keymap bindings)\n"
        )
        self.assertEqual([], RULES.check_runtime_ast("core/packages/etaf/lisp/x.el", good))

    def test_replace_regexp_match_data_and_call_process_and_nocopy(self):
        bad = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun etaf-f (s out-buf err-buf)\n"
            "  (replace-regexp-in-string \"a\" (lambda (m) (string-trim m)) s)\n"
            "  (call-process \"true\" nil (list out-buf err-buf) nil)\n"
            "  (encode-coding-string s 'utf-8 t))\n"
        )
        errs = RULES.check_runtime_ast("core/packages/etaf/lisp/x.el", bad)
        rules_hit = {msg.split("]")[0].lstrip("[") for _, _, msg in errs}
        self.assertIn("replace-regexp-match-data", rules_hit)
        self.assertIn("call-process-stderr-buffer", rules_hit)
        self.assertIn("encode-coding-nocopy", rules_hit)

        good = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun etaf-f (s out-buf err-file)\n"
            "  (replace-regexp-in-string \"a\" (lambda (m) (save-match-data (string-trim m))) s)\n"
            "  (call-process \"true\" nil (list out-buf err-file) nil)\n"
            "  (encode-coding-string s 'utf-8))\n"
        )
        self.assertEqual([], RULES.check_runtime_ast("core/packages/etaf/lisp/x.el", good))

    def test_native_event_sync_prompt_and_u3000_rejected(self):
        bad = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun demo-v ()\n"
            "  (etaf-view\n"
            "    (box :on-native-event (lambda (_ev) (y-or-n-p \"Ok?\"))\n"
            "      (text \"\u3000\u3000段落\"))))\n"
        )
        errs = RULES.check_runtime_ast("apps/demo/lisp/demo-views.el", bad, is_app_or_game=True)
        rules_hit = {msg.split("]")[0].lstrip("[") for _, _, msg in errs}
        self.assertIn("native-event-sync-prompt", rules_hit)
        self.assertIn("no-fullwidth-space-indent", rules_hit)

        good = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun demo-v ()\n"
            "  (etaf-view\n"
            "    (box :on-native-event (lambda (_ev) (run-at-time 0 nil (lambda () (y-or-n-p \"Ok?\"))))\n"
            "      (text \"  段落\"))))\n"
        )
        self.assertEqual([], RULES.check_runtime_ast("apps/demo/lisp/demo-views.el", good, is_app_or_game=True))

    def test_keyboard_a11y_active_only_and_violation(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "bad.el"
            p.write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(defun v () (etaf-view (box :role 'checkbox :on-press #'ignore \"Go\")))\n",
                encoding="utf-8",
            )
            self.assertEqual(1, len(A11Y.check_file(p)))
            p.write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(defun v () (etaf-view (box :role 'checkbox :on-press #'ignore :tab-index 0 \"Go\")))\n",
                encoding="utf-8",
            )
            self.assertEqual([], A11Y.check_file(p))
            p.write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(defun v () (etaf-view (box :on-press #'ignore \"Go\")))\n",
                encoding="utf-8",
            )
            self.assertEqual([], A11Y.check_file(p))

    def test_ablation_failure_mode_lints(self):
        bad = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun demo-wide (s buf)\n"
            "  \"This docstring first line intentionally exceeds eighty columns to trigger the static width gate.\"\n"
            "  (declare (important-return-value t))\n"
            "  (string-pixel-width s buf))\n"
        )
        errs = RULES.check_runtime_ast("apps/demo/lisp/demo.el", bad, is_app_or_game=True)
        rules_hit = {msg.split("]")[0].lstrip("[") for _, _, msg in errs}
        self.assertIn("emacs29-string-pixel-width-2arg", rules_hit)
        self.assertIn("emacs29-declare-important-return-value", rules_hit)
        self.assertIn("docstring-width-80", rules_hit)

        good = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defun demo-ok (s)\n"
            "  \"Short docstring well under eighty columns.\"\n"
            "  (string-pixel-width s))\n"
        )
        self.assertEqual([], RULES.check_runtime_ast("apps/demo/lisp/demo.el", good, is_app_or_game=True))

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            pkg = root / "apps/demo"
            (pkg / "lisp").mkdir(parents=True)
            entry = pkg / "demo.el"
            entry.write_text(
                ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n"
                ";;;###autoload (autoload 'demo-helper \"demo\" nil t)\n"
                "(require 'demo-core)\n(provide 'demo)\n",
                encoding="utf-8",
            )
            (pkg / "lisp/demo-core.el").write_text(
                ";;; demo-core.el --- Core -*- lexical-binding: t; -*-\n"
                "(defun demo-helper () \"Not interactive.\" t)\n",
                encoding="utf-8",
            )
            al_errs = RULES.check_autoload_interactive(root, entry)
            self.assertEqual(1, len(al_errs))
            self.assertIn("autoload-interactive-mismatch", al_errs[0][2])

    def test_rules_17_to_22_anti_corruption_gates(self):
        bad = (
            ";;; -*- lexical-binding: t; -*-\n"
            "(defcustom demo-render-mode 'fast \"Bad suffix.\" :type 'symbol)\n"
            "(defun demo-leak () \"Read private dir.\" \"~/.pi/agent/foo\")\n"
        )
        errs = RULES.check_runtime_ast("apps/demo/lisp/demo.el", bad, is_app_or_game=True)
        rules_hit = {msg.split("]")[0].lstrip("[") for _, _, msg in errs}
        self.assertIn("defcustom-no-mode-suffix", rules_hit)
        self.assertIn("no-personal-path-leak", rules_hit)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts/baselines").mkdir(parents=True)
            (root / "scripts/baselines/quality-ratchet.json").write_text(
                '{"schema": 1, "files": {}, "pkg_cycles": {}}\n', encoding="utf-8"
            )
            (root / "workspace.json").write_text(
                '{"schema": 3, "packages": {"demo": {"path": "apps/demo", "role": "application"}}}\n',
                encoding="utf-8",
            )
            pkg = root / "apps/demo"
            (pkg / "lisp").mkdir(parents=True)
            (pkg / "demo.el").write_text(
                ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n(provide 'demo)\n",
                encoding="utf-8",
            )
            (pkg / "lisp/demo-views.el").write_text(
                ";;; demo-views.el --- Views -*- lexical-binding: t; -*-\n"
                "(require 'demo-app)\n"
                "(defun demo-v () (ignore-errors (run-at-time 0 nil #'ignore)))\n"
                "(provide 'demo-views)\n",
                encoding="utf-8",
            )
            (pkg / "lisp/demo-app.el").write_text(
                ";;; demo-app.el --- App -*- lexical-binding: t; -*-\n"
                "(declare-function demo-v \"demo-views\" ())\n"
                "(provide 'demo-app)\n",
                encoding="utf-8",
            )
            v_errs, _ = RULES.check_workspace(root)
            hit = {msg.split("]")[0].lstrip("[") for _, _, msg in v_errs}
            self.assertIn("no-silent-error-swallowing", hit)
            self.assertIn("view-purity-ratchet", hit)
            self.assertIn("intra-pkg-module-dag-ratchet", hit)

    def test_upgraded_tarjan_scc_named_swallower_and_lexical_view_purity(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts/baselines").mkdir(parents=True)
            (root / "scripts/baselines/quality-ratchet.json").write_text(
                '{"schema": 2, "files": {}, "pkg_cycles": {}, "backend_leaks": {}}\n', encoding="utf-8"
            )
            (root / "workspace.json").write_text(
                '{"schema": 3, "packages": {"demo": {"path": "apps/demo", "role": "application"}}}\n',
                encoding="utf-8",
            )
            pkg = root / "apps/demo"
            (pkg / "lisp").mkdir(parents=True)
            (pkg / "demo.el").write_text(
                ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n(provide 'demo)\n",
                encoding="utf-8",
            )
            # 3-node directed cycle (a -> b -> c -> a) caught by Tarjan SCC, plus named _err swallower
            # and lexical etaf-view run-at-time in a non-`-views.el` file.
            (pkg / "lisp/demo-a.el").write_text(
                ";;; demo-a.el --- A -*- lexical-binding: t; -*-\n"
                "(require 'demo-b)\n"
                "(defun demo-a () (condition-case _err (demo-b) (error nil)))\n"
                "(defun demo-side () (etaf-view (box (run-at-time 0 nil #'ignore))))\n"
                "(provide 'demo-a)\n",
                encoding="utf-8",
            )
            (pkg / "lisp/demo-b.el").write_text(
                ";;; demo-b.el --- B -*- lexical-binding: t; -*-\n"
                "(require 'demo-c)\n"
                "(defun demo-b () (demo-c))\n"
                "(provide 'demo-b)\n",
                encoding="utf-8",
            )
            (pkg / "lisp/demo-c.el").write_text(
                ";;; demo-c.el --- C -*- lexical-binding: t; -*-\n"
                "(require 'demo-a)\n"
                "(defun demo-c () t)\n"
                "(provide 'demo-c)\n",
                encoding="utf-8",
            )
            v_errs, _ = RULES.check_workspace(root)
            hit = {msg.split("]")[0].lstrip("[") for _, _, msg in v_errs}
            self.assertIn("no-silent-error-swallowing", hit)
            self.assertIn("view-purity-ratchet", hit)
            self.assertIn("intra-pkg-module-dag-ratchet", hit)

    def test_rule_23_rejects_autoload_load_path_pollution(self):
        bad = (
            ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n"
            ";;;###autoload\n"
            "(eval-and-compile (add-to-list 'load-path \"lisp\"))\n"
            "(provide 'demo)\n"
        )
        errs = RULES.check_runtime_ast("apps/demo/demo.el", bad, is_app_or_game=True)
        self.assertTrue(any("no-autoload-load-path-pollution" in msg for _, _, msg in errs))

    def test_rule_24_enforces_single_package_prefix(self):
        bad = (
            ";;; etaf-ui-demo.el --- Demo -*- lexical-binding: t; -*-\n"
            "(defun etaf-button () t)\n"
            "(provide 'etaf-ui-demo)\n"
        )
        errs = RULES.check_runtime_ast("core/packages/etaf-ui/lisp/etaf-ui-demo.el", bad)
        self.assertTrue(any("single-package-prefix" in msg for _, _, msg in errs))

        # Enforced across all packages (e.g. apps/demo), with explicit domain sub-prefixes for etaf-media.
        app_bad = (
            ";;; demo-shell.el --- Shell -*- lexical-binding: t; -*-\n"
            "(defun etaf-taskbar () t)\n"
            "(provide 'demo-shell)\n"
        )
        app_errs = RULES.check_runtime_ast("apps/demo/lisp/demo-shell.el", app_bad, is_app_or_game=True)
        self.assertTrue(any("single-package-prefix" in msg for _, _, msg in app_errs))

        media_ok = (
            ";;; etaf-media-video.el --- Video -*- lexical-binding: t; -*-\n"
            "(etaf-define-component etaf-video (&key src) :view (box))\n"
            "(defun etaf-video-play () t)\n"
            "(defun etaf-pip-open () t)\n"
            "(provide 'etaf-media-video)\n"
        )
        self.assertEqual([], RULES.check_runtime_ast("core/packages/etaf-media/lisp/etaf-media-video.el", media_ok))

    def test_rule_9_sequential_let_star_and_when_match_data_clobbering(self):
        bad = (
            ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n"
            "(defun demo-let-star (line)\n"
            "  (when (string-match \"\\\\`\\\\([ \t]*\\\\)\\\\(.*\\\\)\\\\'\" line)\n"
            "    (let* ((ws (replace-regexp-in-string \"\\t\" \"  \" (match-string 1 line)))\n"
            "           (body (match-string 2 line)))\n"
            "      (cons ws body))))\n"
            "(defun demo-when-seq (s other)\n"
            "  (when (string-match \"\\\\`\\\\([a-z]+\\\\):\\\\([0-9]+\\\\)\\\\'\" s)\n"
            "    (string-replace \"-\" \"_\" other)\n"
            "    (match-end 2)))\n"
            "(defun demo-inner-string-match (s)\n"
            "  (if (string-match \"\\\\`\\\\([a-z]+\\\\):\\\\([0-9]+\\\\)\\\\'\" s)\n"
            "      (let* ((k (match-string 1 s))\n"
            "             (has-a (string-match \"a\" k))\n"
            "             (v (match-string 2 s)))\n"
            "        (list k has-a v))\n"
            "    nil))\n"
        )
        errs = RULES.check_runtime_ast("apps/demo/lisp/demo.el", bad, is_app_or_game=True)
        clobbers = [msg for _, _, msg in errs if "match-data-clobber" in msg]
        self.assertEqual(3, len(clobbers), clobbers)

        good = (
            ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n"
            "(defun demo-let-star-safe (line)\n"
            "  (when (string-match \"\\\\`\\\\([ \t]*\\\\)\\\\(.*\\\\)\\\\'\" line)\n"
            "    (let* ((raw1 (match-string 1 line))\n"
            "           (raw2 (match-string 2 line))\n"
            "           (ws (replace-regexp-in-string \"\\t\" \"  \" raw1)))\n"
            "      (cons ws raw2))))\n"
            "(defun demo-intervening-match (s)\n"
            "  (when (string-match \"foo\" s)\n"
            "    (string-trim s)\n"
            "    (when (string-match \"\\\\([0-9]+\\\\)\" s)\n"
            "      (match-string 1 s))))\n"
            "(defun demo-saved-match (s)\n"
            "  (when (string-match \"\\\\([a-z]+\\\\)=\\\\([0-9]+\\\\)\" s)\n"
            "    (let* ((k (save-match-data (string-replace \"_\" \"-\" (match-string 1 s))))\n"
            "           (v (match-string 2 s)))\n"
            "      (cons k v))))\n"
        )
        self.assertEqual([], RULES.check_runtime_ast("apps/demo/lisp/demo.el", good, is_app_or_game=True))

    def test_per_path_check_workspace_enforces_pkg_cycles(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "scripts/baselines").mkdir(parents=True)
            (root / "scripts/baselines/quality-ratchet.json").write_text(
                '{"schema": 2, "files": {}, "pkg_cycles": {}, "backend_leaks": {}}\n', encoding="utf-8"
            )
            (root / "workspace.json").write_text(
                '{"schema": 3, "packages": {"demo": {"path": "apps/demo", "role": "application"}}}\n',
                encoding="utf-8",
            )
            pkg = root / "apps/demo"
            (pkg / "lisp").mkdir(parents=True)
            (pkg / "demo.el").write_text(
                ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n(provide 'demo)\n",
                encoding="utf-8",
            )
            (pkg / "lisp/demo-a.el").write_text(
                ";;; demo-a.el --- A -*- lexical-binding: t; -*-\n"
                "(require 'demo-b)\n(provide 'demo-a)\n",
                encoding="utf-8",
            )
            (pkg / "lisp/demo-b.el").write_text(
                ";;; demo-b.el --- B -*- lexical-binding: t; -*-\n"
                "(declare-function demo-a \"demo-a\" ())\n(provide 'demo-b)\n",
                encoding="utf-8",
            )
            v_errs, _ = RULES.check_workspace(root, ["apps/demo"])
            self.assertTrue(any("intra-pkg-module-dag-ratchet" in msg for _, _, msg in v_errs))

    def test_match_data_flow_clobber_and_cli_service_arity_and_undefined_error(self):
        bad = (
            ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n"
            "(defun demo-parse (s)\n"
            "  (while (re-search-forward \"<d p=\\\"\\\\([^\\\"]+\\\\)\\\">\\\\([^<]*\\\\)</d>\" nil t)\n"
            "    (let* ((attrs (split-string (match-string 1) \",\"))\n"
            "           (text (match-string 2)))\n"
            "      (cons attrs text))))\n"
            "(defun demo-call (svc)\n"
            "  (etaf-cli-service-call svc :args '(\"a\")\n"
            "    :on-success (lambda (v _extra) v)))\n"
        )
        errs = RULES.check_runtime_ast("apps/demo/lisp/demo.el", bad, is_app_or_game=True)
        rules_hit = {msg.split("]")[0].lstrip("[") for _, _, msg in errs}
        self.assertIn("match-data-clobber", rules_hit)
        self.assertIn("cli-service-callback-arity", rules_hit)

        good = (
            ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n"
            "(defun demo-parse (s)\n"
            "  (while (re-search-forward \"<d p=\\\"\\\\([^\\\"]+\\\\)\\\">\\\\([^<]*\\\\)</d>\" nil t)\n"
            "    (let* ((raw1 (match-string 1))\n"
            "           (raw2 (match-string 2))\n"
            "           (attrs (split-string raw1 \",\"))\n"
            "           (text (string-trim raw2)))\n"
            "      (cons attrs text))))\n"
            "(defun demo-call (svc)\n"
            "  (etaf-cli-service-call svc :args '(\"a\")\n"
            "    :on-success (lambda (v) v)))\n"
        )
        self.assertEqual([], RULES.check_runtime_ast("apps/demo/lisp/demo.el", good, is_app_or_game=True))

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            pkg = root / "apps/demo"
            (pkg / "lisp").mkdir(parents=True)
            (pkg / "demo.el").write_text(
                ";;; demo.el --- Demo -*- lexical-binding: t; -*-\n(provide 'demo)\n",
                encoding="utf-8",
            )
            (pkg / "lisp/demo-err.el").write_text(
                ";;; demo-err.el --- Err -*- lexical-binding: t; -*-\n"
                "(defun demo-f () (condition-case nil (foo) (etaf-nonexistent-error nil)))\n"
                "(provide 'demo-err)\n",
                encoding="utf-8",
            )
            ws_errs, _ = RULES.check_workspace(root)
            self.assertTrue(any("undefined-error-condition" in msg for _, _, msg in ws_errs))


if __name__ == "__main__":
    unittest.main()
