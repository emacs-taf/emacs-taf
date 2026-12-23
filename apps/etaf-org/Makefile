.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
# Providers are siblings in the workspace and in a standalone clone;
# override PROVIDER_ROOT to pin another checkout.
PROVIDER_ROOT ?= $(if $(wildcard ../../core/packages/etaf),../../core/packages,$(if $(wildcard ../etaf/etaf.el),..,../..))
LOAD_PATH = -L . -L lisp -L tests -L $(PROVIDER_ROOT)/etaf -L $(PROVIDER_ROOT)/etaf-anim -L $(PROVIDER_ROOT)/etaf-data -L $(PROVIDER_ROOT)/etaf-media -L $(PROVIDER_ROOT)/etaf-ui -L $(PROVIDER_ROOT)/etaf-shell -L $(PROVIDER_ROOT)/etaf-doc -L $(PROVIDER_ROOT)/ebox -L $(PROVIDER_ROOT)/etaf-text-metrics -L $(PROVIDER_ROOT)/ecss
SOURCES = lisp/etaf-org-entities.el lisp/etaf-org-theme.el
SOURCES += lisp/etaf-org-node.el lisp/etaf-org-edit.el
SOURCES += lisp/etaf-org-parse-core.el lisp/etaf-org-parse-inlines.el
SOURCES += lisp/etaf-org-parse-blocks.el lisp/etaf-org-parse-directives.el
SOURCES += lisp/etaf-org-parse.el lisp/etaf-org-derive.el
SOURCES += lisp/etaf-org-state.el
SOURCES += lisp/etaf-org-cache.el lisp/etaf-org-qrcode.el
SOURCES += lisp/etaf-org-typeset.el lisp/etaf-org-assets-query.el
SOURCES += lisp/etaf-org-assets.el
SOURCES += lisp/etaf-org-model-nav.el lisp/etaf-org-model-media.el
SOURCES += lisp/etaf-org-model-links.el lisp/etaf-org-model.el
SOURCES += lisp/etaf-org-env.el
SOURCES += lisp/etaf-org-views-inline.el lisp/etaf-org-views-blocks.el
SOURCES += lisp/etaf-org-views-code.el lisp/etaf-org-views-chrome.el
SOURCES += lisp/etaf-org-views.el
SOURCES += lisp/etaf-org-nodes-core.el lisp/etaf-org-nodes.el
SOURCES += lisp/etaf-org-widgets.el lisp/etaf-org-widgets-org.el
SOURCES += lisp/etaf-org-live.el lisp/etaf-org-app-commands.el
SOURCES += lisp/etaf-org-app.el
SOURCES += etaf-org.el
SOURCES += examples/etaf-org-demo.el
SOURCES += scripts/etaf-org-gui-probe.el
SOURCES += benchmarks/performance-scenarios.el

.PHONY: compile load check clean structure-check setup-hooks acceptance api-check test benchmark

compile:
	rm -f *.elc lisp/*.elc tests/*.elc examples/*.elc scripts/*.elc benchmarks/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		--eval '(require (quote cl-lib))' \
		--eval '(unless (cl-every (function byte-compile-file) (quote ($(foreach file,$(SOURCES),"$(file)")))) (kill-emacs 1))'

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(require (quote etaf-org))' --eval '(princ "etaf-org load OK\n")'

check: structure-check compile acceptance api-check

structure-check:
	@test -f ../../scripts/check-repository.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C apps/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	python3 ../../scripts/check-repository.py --root . --skip-api

setup-hooks:
	@echo "jj does not run Git hooks; the container's 'make setup-hooks' explains what to check."

acceptance:
	@test -f ../../scripts/run-acceptance.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C apps/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	python3 ../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"

api-check:
	@test -f ../../scripts/check-api.el || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C apps/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	$(EMACS) -Q --batch -L . $(LOAD_PATH) --eval '(setq load-prefer-newer t)' -l ../../scripts/check-api.el

test: acceptance

benchmark:
	$(EMACS) -Q --batch $(LOAD_PATH) -l benchmarks/render-large-document.el

clean:
	rm -f *.elc lisp/*.elc tests/*.elc examples/*.elc scripts/*.elc benchmarks/*.elc
