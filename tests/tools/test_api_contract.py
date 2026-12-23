"""Public boundary checks use source fixtures rather than implementation details."""
import importlib.util
from pathlib import Path
import tempfile
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('api', ROOT/'scripts/check-api.py')
API = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(API)


class BoundaryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for name in ('provider', 'consumer'):
            base = self.root/name
            (base/'lisp').mkdir(parents=True)
            (base/(name+'.el')).write_text(
                f';;; Commentary:\n;; Function: {name}-open ()\n;; Return a new instance.\n'
                f';;; Code:\n(defun {name}-open () t)\n(provide \'{name})\n')
        (self.root/'provider/lisp/provider-core.el').write_text(
            "(defun provider-helper () t)\n(defun provider--private () t)\n(provide 'provider-core)\n")

    def check(self, code):
        (self.root/'consumer/lisp/consumer-core.el').write_text(code)
        return '\n'.join(API.check({n:API.package(self.root/n) for n in ('provider', 'consumer')}))

    def test_public_calls_and_function_references_pass(self):
        self.assertEqual('', self.check("(require 'provider)\n(provider-open)\n(mapcar #'provider-open nil)"))

    def test_declared_dependencies_match_the_sources(self):
        entry = self.root/'consumer/consumer.el'
        body = (";;; Commentary:\n;; Function: consumer-open ()\n;; Return a new instance.\n"
                ";;; Code:\n(defun consumer-open () t)\n(provide 'consumer)\n")
        header = ';; Package-Requires: ((emacs "29.1") (provider "1.0.0"))\n'
        entry.write_text(header + body)
        self.assertEqual('', self.check("(require 'provider)\n(provider-open)"))
        self.assertIn('declares provider, which no source uses', self.check("(defun unrelated () t)"))
        entry.write_text(';; Package-Requires: ((emacs "29.1"))\n' + body)
        self.assertIn('Package-Requires omits provider', self.check('(provider-open)'))

    def test_own_package_private_calls_in_test_helpers_are_rejected(self):
        tests = self.root/'provider/tests'
        tests.mkdir()
        (tests/'public-tests.el').write_text(
            "(defun test-helper () (provider-helper))\n"
            "(ert-deftest public-case () (test-helper))\n")
        self.assertIn('provider-helper', self.check('(provider-open)'))

    def test_opt_in_unit_tests_may_call_own_single_dash_modules_but_not_private_or_cross_pkg(self):
        unit = self.root/'provider/tests/unit'
        unit.mkdir(parents=True)
        (unit/'core-unit-tests.el').write_text(
            "(require 'provider-core)\n"
            "(ert-deftest unit-ok () (provider-helper))\n")
        self.assertEqual('', self.check('(provider-open)'))
        (unit/'core-unit-tests.el').write_text(
            "(require 'provider-core)\n"
            "(ert-deftest unit-bad () (provider--private))\n")
        self.assertIn('provider--private', self.check('(provider-open)'))

    def test_unlisted_nonprivate_name_is_not_an_export(self):
        self.assertIn('internal to provider', self.check('(provider-helper)'))

    def test_quoted_private_callback_is_rejected(self):
        self.assertIn('provider--private', self.check("(mapcar #'provider--private nil)"))

    def test_internal_library_imports_are_rejected(self):
        self.assertIn('internal feature', self.check("(require 'provider-core)"))
        self.assertIn('direct load', self.check('(load "../provider/lisp/provider-core.el")'))
        self.assertIn('internal library', self.check('(declare-function provider-open "provider-core" ())'))

    def test_comments_and_docstrings_are_not_calls(self):
        self.assertEqual('', self.check('; provider--private\n(defun consumer-doc () "provider--private" t)'))

    def test_literal_reflection_cannot_bypass_the_boundary(self):
        self.assertIn('reflective reference', self.check('(intern "provider--private")'))

    def test_shadowing_a_provider_symbol_is_rejected(self):
        self.assertIn('also owned', self.check('(defun provider-helper () nil)'))

    def test_generated_struct_accessors_and_aliases_are_internal(self):
        p = self.root/'provider/lisp/provider-core.el'
        p.write_text("(cl-defstruct (provider-state (:constructor provider-state-create)) value)\n"
                     "(defalias 'provider-alias #'ignore)\n")
        self.assertIn('provider-state-value', self.check('(provider-state-value state)'))
        self.assertIn('provider-state-create', self.check('(provider-state-create)'))
        self.assertIn('provider-alias', self.check('(provider-alias)'))

    @unittest.skipUnless(shutil.which('emacs'), 'batch Emacs is unavailable')
    def test_runtime_gate_rejects_signature_drift_and_missing_bindings(self):
        entry = self.root/'provider/provider.el'
        original = entry.read_text()
        def run():
            return subprocess.run(['emacs', '-Q', '--batch', '-l', str(ROOT/'scripts/check-api.el')],
                                  cwd=entry.parent, capture_output=True, text=True)
        self.assertEqual(run().returncode, 0)
        entry.write_text(original.replace('Function: provider-open ()', 'Function: provider-open (item)'))
        result = run()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('signature drift', result.stdout + result.stderr)
        entry.write_text(original.replace('(defun provider-open () t)', ''))
        result = run()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('unavailable after loading', result.stdout + result.stderr)

    @unittest.skipUnless(shutil.which('emacs'), 'batch Emacs is unavailable')
    def test_runtime_gate_rejects_unrequired_submodules_for_public_and_internal_decls(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root/'lisp').mkdir()
            (root/'lisp/demo-sub.el').write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(defun demo-extra () t)\n"
                "(defun demo--helper () t)\n"
                "(provide 'demo-sub)\n")
            (root/'lisp/demo-main.el').write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                "(declare-function demo--helper \"demo-sub\" ())\n"
                "(defun demo-open () (demo--helper))\n"
                "(provide 'demo-main)\n")
            entry = root/'demo.el'

            def run():
                return subprocess.run(
                    ['emacs', '-Q', '--batch', '-L', str(root), '-L', str(root/'lisp'),
                     '-l', str(ROOT/'scripts/check-api.el')],
                    cwd=root, capture_output=True, text=True)

            # 1. Public API living in an unrequired lisp/ file fails immediately
            entry.write_text(
                ";;; -*- lexical-binding: t; -*-\n;;; Commentary:\n"
                ";; Function: demo-open ()\n;; Open demo.\n"
                ";; Function: demo-extra ()\n;; Extra helper.\n"
                ";;; Code:\n(require 'demo-main)\n(provide 'demo)\n")
            res = run()
            self.assertNotEqual(res.returncode, 0)
            self.assertIn('Declared Function demo-extra is unavailable after loading the entry',
                          res.stdout + res.stderr)

            # 2. Private declare-function into an unrequired lisp/ file fails even with no public API there
            entry.write_text(
                ";;; -*- lexical-binding: t; -*-\n;;; Commentary:\n"
                ";; Function: demo-open ()\n;; Open demo.\n"
                ";;; Code:\n(require 'demo-main)\n(provide 'demo)\n")
            res = run()
            self.assertNotEqual(res.returncode, 0)
            self.assertIn('demo--helper', res.stdout + res.stderr)
            self.assertIn('void after loading demo.el', res.stdout + res.stderr)

            # 3. Requiring demo-sub makes both checks pass
            entry.write_text(
                ";;; -*- lexical-binding: t; -*-\n;;; Commentary:\n"
                ";; Function: demo-open ()\n;; Open demo.\n"
                ";; Function: demo-extra ()\n;; Extra helper.\n"
                ";;; Code:\n(require 'demo-main)\n(require 'demo-sub)\n(provide 'demo)\n")
            res = run()
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_api_declaration_requires_usage_and_has_no_duplicates(self):
        p=self.root/'provider/provider.el'
        p.write_text(';;; Commentary:\n;; Function: provider-open\n;; Function: provider-open ()\n;;; Code:\n')
        errors='\n'.join(API.declarations(p)[1])
        self.assertIn('calling signature', errors)
        self.assertIn('duplicate', errors)
        self.assertIn('documentation', errors)


class StandaloneExampleCommandTests(unittest.TestCase):
    def test_example_entry_owns_its_public_api_not_the_framework(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root/'framework.el').write_text(
                ';;; -*- lexical-binding: t; -*-\n;;; Commentary:\n'
                ';; Function: framework-start ()\n;; Start an instance.\n;;; Code:\n'
                "(defun framework-start () t)\n(defun framework--private () t)\n(provide 'framework)\n")
            example = root/'examples/arena'
            (example/'lisp').mkdir(parents=True)
            entry = example/'arena.el'
            source = (';;; -*- lexical-binding: t; -*-\n;;; Commentary:\n'
                      ';; Function: arena-open ()\n;; Open a game.\n;;; Code:\n'
                      "(require 'framework)\n(require 'arena-world)\n"
                      "(defun arena-open () (framework-start))\n(provide 'arena)\n")
            entry.write_text(source)
            (example/'lisp/arena-world.el').write_text(
                ';;; -*- lexical-binding: t; -*-\n'
                "(defun arena--private () t)\n(provide 'arena-world)\n")
            (root/'tests').mkdir()
            tests = root/'tests/game-tests.el'

            def run(code):
                tests.write_text(';;; -*- lexical-binding: t; -*-\n' + code)
                return subprocess.run(
                    ['python3', str(ROOT/'scripts/check-api.py'), '--root', directory],
                    capture_output=True, text=True)

            result = run("(require 'arena)\n(arena-open)\n")
            self.assertEqual(0, result.returncode, result.stderr)
            for code, diagnostic in [("(arena--private)", 'internal to'),
                                     ("(require 'arena-world)", 'internal feature'),
                                     ('(load "arena-world")', 'direct load')]:
                with self.subTest(code=code):
                    result = run(code)
                    self.assertNotEqual(0, result.returncode)
                    self.assertIn(diagnostic, result.stderr)
            entry.write_text(source.replace('(framework-start)', '(framework--private)'))
            result = run("(arena-open)")
            self.assertNotEqual(0, result.returncode)
            self.assertIn('framework--private is internal', result.stderr)
            entry.write_text(source.replace(';; Open a game.\n', ''))
            result = run("(arena-open)")
            self.assertNotEqual(0, result.returncode)
            self.assertIn('needs usage/behavior documentation', result.stderr)


class DeclarationCommandTests(unittest.TestCase):
    def test_distinct_bindings_share_a_symbol_but_not_a_namespace(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            entry = root / 'sample.el'
            def run(records):
                entry.write_text(';;; Commentary:\n' + records +
                                 ";;; Code:\n(provide 'sample)\n")
                return subprocess.run(
                    ['python3', str(ROOT/'scripts/check-api.py'), '--root', directory],
                    capture_output=True, text=True)
            result = run(';; Function: sample-error (object)\n;; Read an error value.\n'
                         ';; Error: sample-error\n;; Signal an invalid operation.\n')
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            for first, second in [('Function', 'Function'), ('Function', 'Macro'),
                                  ('Variable', 'Hook'), ('Error', 'Error')]:
                with self.subTest(first=first, second=second):
                    result = run(f';; {first}: sample-value ()\n;; First binding.\n'
                                 f';; {second}: sample-value ()\n;; Duplicate binding.\n')
                    self.assertNotEqual(0, result.returncode)
                    self.assertIn('duplicate API declaration', result.stderr)

    @unittest.skipUnless(shutil.which('emacs'), 'batch Emacs is unavailable')
    def test_same_named_function_and_error_are_both_verified(self):
        with tempfile.TemporaryDirectory() as directory:
            entry = Path(directory)/'sample.el'
            source = (";;; Commentary:\n"
                      ";; Function: sample-error (object)\n;; Read an error value.\n"
                      ";; Error: sample-error\n;; Signal invalid input.\n"
                      ";;; Code:\n"
                      "(defun sample-error (object) object)\n"
                      "(define-error 'sample-error \"Invalid input\")\n"
                      "(provide 'sample)\n")
            def run(text):
                entry.write_text(text)
                return subprocess.run(
                    ['emacs', '-Q', '--batch', '-l', str(ROOT/'scripts/check-api.el')],
                    cwd=directory, capture_output=True, text=True)
            result = run(source)
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            for removed in ["(defun sample-error (object) object)\n",
                            "(define-error 'sample-error \"Invalid input\")\n"]:
                result = run(source.replace(removed, ''))
                self.assertNotEqual(0, result.returncode)
                self.assertIn('unavailable after loading', result.stdout + result.stderr)

    @unittest.skipUnless(shutil.which('emacs'), 'batch Emacs is unavailable')
    def test_private_and_undeclared_interactive_commands_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            entry = Path(directory)/'sample.el'
            base = (";;; Commentary:\n"
                    ";; Function: sample-open ()\n;; Open sample.\n"
                    ";;; Code:\n"
                    "(defun sample-open () (interactive) t)\n")
            def run_el(extra):
                entry.write_text(base + extra + "(provide 'sample)\n")
                return subprocess.run(
                    ['emacs', '-Q', '--batch', '-l', str(ROOT/'scripts/check-api.el')],
                    cwd=directory, capture_output=True, text=True)
            def run_py(extra):
                entry.write_text(base + extra + "(provide 'sample)\n")
                return subprocess.run(
                    ['python3', str(ROOT/'scripts/check-api.py'), '--root', directory],
                    capture_output=True, text=True)
            clean_extra = (
                "(defun sample--step () t)\n"
                "(define-derived-mode sample--mode special-mode \"S\" \"Doc.\" :interactive nil)\n"
                "(defconst sample--step-cmd\n"
                "  (let ((s (make-symbol \"sample--step\")))\n"
                "    (fset s (lambda () (interactive) (sample--step))) s))\n"
            )
            r_el = run_el(clean_extra)
            self.assertEqual(0, r_el.returncode, r_el.stdout + r_el.stderr)
            r_py = run_py(clean_extra)
            self.assertEqual(0, r_py.returncode, r_py.stdout + r_py.stderr)

            # Private `--' interactive defun fails both check-api.el and check-api.py
            priv_defun = "(defun sample--leak () (interactive) t)\n"
            self.assertNotEqual(0, run_el(priv_defun).returncode)
            self.assertIn('Private interactive command(s) leak into M-x: sample--leak',
                          run_el(priv_defun).stdout + run_el(priv_defun).stderr)
            self.assertNotEqual(0, run_py(priv_defun).returncode)
            self.assertIn('private interactive defun sample--leak leaks into M-x',
                          run_py(priv_defun).stderr)

            # Private `--' mode without :interactive nil fails both gates
            priv_mode = "(define-derived-mode sample--mode special-mode \"S\" \"Doc.\")\n"
            self.assertNotEqual(0, run_el(priv_mode).returncode)
            self.assertIn('sample--mode', run_el(priv_mode).stdout + run_el(priv_mode).stderr)
            self.assertNotEqual(0, run_py(priv_mode).returncode)
            self.assertIn('private interactive define-derived-mode sample--mode',
                          run_py(priv_mode).stderr)

            # Undeclared single-dash interactive command fails both gates
            undec = "(defun sample-secret-cmd () (interactive) t)\n"
            self.assertNotEqual(0, run_el(undec).returncode)
            self.assertIn('Undeclared interactive command(s) leak into M-x: sample-secret-cmd',
                          run_el(undec).stdout + run_el(undec).stderr)
            self.assertNotEqual(0, run_py(undec).returncode)
            self.assertIn('undeclared interactive defun sample-secret-cmd',
                          run_py(undec).stderr)

            # Named easy-menu-define creates an undeclared M-x command; nil symbol is clean
            clean_menu = (
                "(require 'easymenu)\n"
                "(defvar sample--map (make-sparse-keymap))\n"
                "(easy-menu-define nil sample--map \"Doc\" '(\"S\" [\"Open\" sample-open t]))\n"
            )
            self.assertEqual(0, run_el(clean_menu).returncode, run_el(clean_menu).stderr)
            self.assertEqual(0, run_py(clean_menu).returncode, run_py(clean_menu).stderr)
            leaky_menu = (
                "(require 'easymenu)\n"
                "(defvar sample--map (make-sparse-keymap))\n"
                "(easy-menu-define sample-menu sample--map \"Doc\" '(\"S\" [\"Open\" sample-open t]))\n"
            )
            self.assertNotEqual(0, run_el(leaky_menu).returncode)
            self.assertIn('sample-menu', run_el(leaky_menu).stdout + run_el(leaky_menu).stderr)
            self.assertNotEqual(0, run_py(leaky_menu).returncode)
            self.assertIn('easy-menu-define sample-menu', run_py(leaky_menu).stderr)

            # Nested interactive defun inside (when t ...), defsubst, fset interactive lambda,
            # and interactive autoload all fail both gates
            for snippet, sym in [
                ("(when t (defun sample--nested () (interactive) t))\n", "sample--nested"),
                ("(defsubst sample--sub () (interactive) t)\n", "sample--sub"),
                ("(fset 'sample--dyn (lambda () (interactive) t))\n", "sample--dyn"),
                ("(autoload 'sample--auto \"sample\" nil t)\n", "sample--auto"),
            ]:
                with self.subTest(sym=sym):
                    res_el = run_el(snippet)
                    self.assertNotEqual(0, res_el.returncode, f'check-api.el missed {sym}')
                    self.assertIn(sym, res_el.stdout + res_el.stderr)
                    res_py = run_py(snippet)
                    self.assertNotEqual(0, res_py.returncode, f'check-api.py missed {sym}')
                    self.assertIn(sym, res_py.stderr)

            # Custom macro generating a private interactive command is caught at runtime by mapatoms
            macro_leak = (
                "(defmacro sample--defcmd (name) `(defun ,name () (interactive) t))\n"
                "(sample--defcmd sample--from-macro)\n"
            )
            res_macro = run_el(macro_leak)
            self.assertNotEqual(0, res_macro.returncode)
            self.assertIn('sample--from-macro', res_macro.stdout + res_macro.stderr)

            # Private helper marked ;;;###autoload fails both gates
            priv_auto = ";;;###autoload\n(defun sample--helper () t)\n"
            res_el_auto = run_el(priv_auto)
            self.assertNotEqual(0, res_el_auto.returncode)
            self.assertIn('sample--helper', res_el_auto.stdout + res_el_auto.stderr)
            res_py_auto = run_py(priv_auto)
            self.assertNotEqual(0, res_py_auto.returncode)
            self.assertIn('sample--helper', res_py_auto.stderr)

    @unittest.skipUnless(shutil.which('emacs'), 'batch Emacs is unavailable')
    def test_bare_autoload_on_non_interactive_mode_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            entry = root / 'sample.el'
            base = (";;; -*- lexical-binding: t; -*-\n;;; Commentary:\n"
                    ";; Function: sample-open ()\n;; Open sample.\n"
                    ";; Function: sample-public-mode ()\n;; Enable public mode.\n"
                    ";;; Code:\n"
                    "(defun sample-open () (interactive) t)\n"
                    ";;;###autoload\n"
                    "(define-derived-mode sample-public-mode emacs-lisp-mode \"SP\" \"Doc.\")\n")

            def run_py(extra):
                entry.write_text(base + extra + "(provide 'sample)\n")
                return subprocess.run(
                    ['python3', str(ROOT / 'scripts/check-api.py'), '--root', directory],
                    capture_output=True, text=True)

            def run_el(extra):
                entry.write_text(base + extra + "(provide 'sample)\n")
                return subprocess.run(
                    ['emacs', '-Q', '--batch', '-L', directory,
                     '-l', str(ROOT / 'scripts/check-api.el')],
                    cwd=directory, capture_output=True, text=True)

            # 1. Bare ;;;###autoload over :interactive nil mode fails check-api.py
            bare_dsl = (
                ";;;###autoload\n"
                "(define-derived-mode sample-dsl-mode emacs-lisp-mode \"S\" \"Doc.\" :interactive nil)\n"
            )
            res_py = run_py(bare_dsl)
            self.assertNotEqual(0, res_py.returncode)
            self.assertIn('sample-dsl-mode', res_py.stderr)
            self.assertIn(':interactive nil', res_py.stderr)
            self.assertIn('Emacs 29', res_py.stderr)
            self.assertIn(";;;###autoload (autoload 'sample-dsl-mode \"sample\" nil nil)", res_py.stderr)

            # 2. Explicit non-interactive ;;;###autoload passes both check-api.py and check-api.el
            explicit_dsl = (
                ";;;###autoload (autoload 'sample-dsl-mode \"sample\" \"Doc.\" nil)\n"
                "(define-derived-mode sample-dsl-mode emacs-lisp-mode \"S\" \"Doc.\" :interactive nil)\n"
            )
            res_py = run_py(explicit_dsl)
            self.assertEqual(0, res_py.returncode, res_py.stdout + res_py.stderr)
            res_el = run_el(explicit_dsl)
            self.assertEqual(0, res_el.returncode, res_el.stdout + res_el.stderr)

            # 3. Private -- mode keeps the original private autoload error
            priv_mode = (
                ";;;###autoload\n"
                "(define-derived-mode sample--priv-mode emacs-lisp-mode \"P\" \"Doc.\" :interactive nil)\n"
            )
            res_py = run_py(priv_mode)
            self.assertNotEqual(0, res_py.returncode)
            self.assertIn('private define-derived-mode sample--priv-mode is marked ;;;###autoload',
                          res_py.stderr)
            self.assertNotIn('Emacs 29', res_py.stderr)

            # 4. Long multi-line docstring in a lisp/ submodule still catches :interactive nil
            (root / 'lisp').mkdir()
            long_doc = '\n'.join(f'Line {n}.' for n in range(1, 20))
            (root / 'lisp/sample-sub.el').write_text(
                ";;; -*- lexical-binding: t; -*-\n"
                ";;;###autoload\n"
                f"(define-minor-mode sample-sub-mode\n  \"{long_doc}\"\n  :interactive nil)\n"
                "(provide 'sample-sub)\n"
            )
            res_py = run_py(explicit_dsl)
            self.assertNotEqual(0, res_py.returncode)
            self.assertIn('sample-sub-mode', res_py.stderr)
            self.assertIn('Emacs 29', res_py.stderr)

    def test_chained_autoloads_in_root_entry_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            entry = Path(directory) / 'sample.el'

            def run_py(source):
                entry.write_text(source)
                return subprocess.run(
                    ['python3', str(ROOT / 'scripts/check-api.py'), '--root', directory],
                    capture_output=True, text=True)

            # 1. Chained autoload with string path in body fails
            chained_literal = (
                ";;; -*- lexical-binding: t; -*-\n;;; Commentary:\n"
                ";; Function: sample-demo ()\n"
                ";;;###autoload (autoload 'sample-demo \"sample\" nil t)\n"
                ";; Open demo.\n"
                ";;; Code:\n"
                "(autoload 'sample-demo \"examples/sample-demo\" nil t)\n"
                "(provide 'sample)\n"
            )
            res = run_py(chained_literal)
            self.assertNotEqual(0, res.returncode)
            self.assertIn('chained autoload for sample-demo', res.stderr)
            self.assertIn('Wrong type argument: symbolp, (autoload ...)', res.stderr)

            # 2. Chained autoload with computed file path expression in body fails
            chained_expr = (
                ";;; -*- lexical-binding: t; -*-\n;;; Commentary:\n"
                ";; Function: sample-demo ()\n"
                ";;;###autoload (autoload 'sample-demo \"sample.el\" nil t)\n"
                ";; Open demo.\n"
                ";;; Code:\n"
                "(defconst sample--root default-directory)\n"
                "(when sample--root\n"
                "  (autoload 'sample-demo (expand-file-name \"examples/sample-demo\" sample--root) nil t))\n"
                "(provide 'sample)\n"
            )
            res = run_py(chained_expr)
            self.assertNotEqual(0, res.returncode)
            self.assertIn('chained autoload for sample-demo', res.stderr)

            # 3. Lazy-loading defun wrapper passes
            lazy_wrapper = (
                ";;; -*- lexical-binding: t; -*-\n;;; Commentary:\n"
                ";; Function: sample-demo ()\n"
                ";;;###autoload (autoload 'sample-demo \"sample\" nil t)\n"
                ";; Open demo.\n"
                ";;; Code:\n"
                "(defun sample-demo ()\n"
                "  (interactive)\n"
                "  (load \"examples/sample-demo\" nil t)\n"
                "  (sample-demo))\n"
                "(provide 'sample)\n"
            )
            res = run_py(lazy_wrapper)
            self.assertEqual(0, res.returncode, res.stdout + res.stderr)

            # 4. Direct single-hop autoload (cookie targets leaf file, not root entry) passes
            single_hop = (
                ";;; -*- lexical-binding: t; -*-\n;;; Commentary:\n"
                ";; Function: sample-demo ()\n"
                ";;;###autoload (autoload 'sample-demo \"examples/sample-demo\" nil t)\n"
                ";; Open demo.\n"
                ";;; Code:\n"
                "(provide 'sample)\n"
            )
            res = run_py(single_hop)
            self.assertEqual(0, res.returncode, res.stdout + res.stderr)

            # 5. Standalone ;;;###autoload over direct single-hop autoload passes
            standalone_single_hop = (
                ";;; -*- lexical-binding: t; -*-\n;;; Commentary:\n"
                ";; Function: sample-demo ()\n"
                ";; Open demo.\n"
                ";;; Code:\n"
                ";;;###autoload\n"
                "(autoload 'sample-demo \"examples/sample-demo\" nil t)\n"
                "(provide 'sample)\n"
            )
            res = run_py(standalone_single_hop)
            self.assertEqual(0, res.returncode, res.stdout + res.stderr)

            # 6. Non-chained body autoload without a root cookie passes
            non_chained = (
                ";;; -*- lexical-binding: t; -*-\n;;; Commentary:\n"
                ";; Function: sample-open ()\n"
                ";;;###autoload (autoload 'sample-open \"sample\" nil t)\n"
                ";; Open sample.\n"
                ";;; Code:\n"
                "(autoload 'sample--helper \"sample-extra\" nil nil)\n"
                "(defun sample-open () (interactive) (sample--helper))\n"
                "(provide 'sample)\n"
            )
            res = run_py(non_chained)
            self.assertEqual(0, res.returncode, res.stdout + res.stderr)
