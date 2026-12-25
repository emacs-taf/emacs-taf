.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
EGFX_DIR ?= $(firstword $(wildcard ../../../../emacs-gfx/packages/egfx ../egfx))
POSFRAME_DIR ?= $(lastword $(sort $(wildcard $(HOME)/.emacs.d/elpa/posframe-*)))
LOAD_PATH = -L . -L lisp -L examples -L scripts -L benchmarks -L ../ebox -L ../ecss -L ../ekp $(if $(EGFX_DIR),-L $(EGFX_DIR)) $(if $(POSFRAME_DIR),-L $(POSFRAME_DIR))
SOURCES = lisp/etaf-reactive.el lisp/etaf-context.el lisp/etaf-view.el lisp/etaf-measure.el lisp/etaf-compiler.el lisp/etaf-component.el lisp/etaf-observer.el lisp/etaf-behavior.el lisp/etaf-txn.el lisp/etaf-host-bridge.el lisp/etaf-reconcile.el lisp/etaf-presentation.el lisp/etaf-error-boundary.el lisp/etaf-runtime.el lisp/etaf-portal.el lisp/etaf-controlled-behavior.el lisp/etaf-events.el lisp/etaf-keys-core.el lisp/etaf-keys-workspace.el lisp/etaf-keys.el lisp/etaf-pane.el lisp/etaf-viewport.el lisp/etaf-performance.el lisp/etaf-inspect.el lisp/etaf-animation.el lisp/etaf-async.el lisp/etaf-data-source.el lisp/etaf-data-controller.el lisp/etaf-store.el lisp/etaf-process.el lisp/etaf-cli-service.el lisp/etaf-list-cache.el lisp/etaf-db-conn.el lisp/etaf-db-schema.el lisp/etaf-db-query.el lisp/etaf-db-store.el lisp/etaf-gpu-backend.el lisp/etaf-color.el lisp/etaf-host-theme.el lisp/etaf-editor.el lisp/etaf-field.el lisp/etaf-canvas.el lisp/etaf-svg.el lisp/etaf-tile-grid.el lisp/etaf-svg-stage.el lisp/etaf-text-grid.el lisp/etaf-drop.el lisp/etaf-app.el lisp/etaf-dual-theme-specs.el lisp/etaf-dual-theme.el lisp/etaf-activity.el lisp/etaf-keys-palette.el lisp/etaf-jump.el lisp/etaf-help.el lisp/etaf-shell-key-help.el lisp/etaf-posframe-options.el lisp/etaf-posframe-pool.el lisp/etaf-posframe-chrome.el lisp/etaf-posframe-layout.el lisp/etaf-posframe-panel.el lisp/etaf-posframe-app.el lisp/etaf-posframe-modal.el etaf.el scripts/emacs-gui-verifier.el
SOURCES += benchmarks/performance-scenarios.el
EXAMPLES = examples/etaf-counter-example.el examples/etaf-retained-resize.el examples/etaf-animation-example.el examples/etaf-data-example.el examples/etaf-gpu-mvp-example.el

.PHONY: compile native load checkdoc docs-check metadata-check check clean

compile: clean
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval "(setq load-prefer-newer t byte-compile-error-on-warn t byte-compile-warnings '(not obsolete))" \
		--eval "(load-file \"etaf.el\")" \
		--eval "(dolist (file '($(foreach file,$(SOURCES) $(EXAMPLES),\"$(file)\"))) (unless (byte-compile-file file) (error \"Compilation failed: %s\" file)))"

native: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval "(setq load-prefer-newer t)" --eval "(require 'etaf)" \
		--eval "(dolist (file '($(foreach file,$(filter lisp/% etaf.el,$(SOURCES)),\"$(file)\"))) (native-compile (expand-file-name file)))"

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval "(setq load-prefer-newer t)" --eval "(require 'etaf)" --eval "(princ \"ETAF load OK\\n\")"

docs-check:
	$(EMACS) -Q --batch $(LOAD_PATH) --eval "(setq load-prefer-newer t)" -l tests/etaf-docs-tests.el \
		-f ert-run-tests-batch-and-exit

metadata-check:
	$(EMACS) -Q --batch --eval "(progn (require 'package) (with-temp-buffer (insert-file-contents \"etaf.el\") (let* ((desc (package-buffer-info)) (reqs (package-desc-reqs desc))) (unless (and (eq (package-desc-name desc) 'etaf) (consp (package-desc-version desc)) (assq 'emacs reqs) (assq 'ebox reqs) (assq 'ecss reqs)) (error \"Unexpected ETAF package metadata: %S\" desc)))))"

checkdoc:
	$(EMACS) -Q --batch --eval '(progn (require (quote checkdoc)) (dolist (directory (list "lisp" "examples" "scripts")) (dolist (file (directory-files directory t)) (when (string-suffix-p ".el" file) (checkdoc-file file)))))'

check: structure-check compile acceptance api-check tool-check

.PHONY: tool-check gui-tool-check
tool-check:
	EMACS="$(EMACS)" python3 -m unittest discover -s tests/tools -p 'test_gui_scenarios.py'
	EMACS="$(EMACS)" python3 -m unittest discover -s tests/tools -p 'test_gui_click.py'

gui-tool-check:
	EMACS="$(EMACS)" python3 -m unittest discover -s tests/tools -p 'test_*.py'

clean:
	rm -f *.elc lisp/*.elc examples/*.elc scripts/*.elc benchmarks/*.elc tests/*.elc

.PHONY: structure-check setup-hooks
structure-check:
	@test -f ../../../scripts/check-repository.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	python3 ../../../scripts/check-repository.py --root . --skip-api
	python3 scripts/check-agents-map.py
setup-hooks:
	@echo "jj does not run Git hooks; the container's 'make setup-hooks' explains what to check."

.PHONY: acceptance
acceptance:
	@test -f ../../../scripts/run-acceptance.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	$(if $(POSFRAME_DIR),EMACSLOADPATH="$(POSFRAME_DIR):$(EMACSLOADPATH)") python3 ../../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"

.PHONY: api-check
api-check:
	@test -f ../../../scripts/check-api.el || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	$(EMACS) -Q --batch -L . $(API_PROVIDER_PATH) --eval '(setq load-prefer-newer t)' -l ../../../scripts/check-api.el
API_PROVIDER_PATH = -L ../ecss -L ../ekp -L ../ebox

.PHONY: test
test: acceptance
