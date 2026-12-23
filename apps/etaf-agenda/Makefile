.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
# Providers are siblings in the workspace and in a standalone clone;
# override PROVIDER_ROOT to pin another checkout.
PROVIDER_ROOT ?= $(if $(wildcard ../../core/packages/etaf),../../core/packages,$(if $(wildcard ../etaf/etaf.el),..,../..))
LOAD_PATH = -L . -L lisp -L tests -L $(PROVIDER_ROOT)/etaf -L $(PROVIDER_ROOT)/etaf-anim -L $(PROVIDER_ROOT)/etaf-data -L $(PROVIDER_ROOT)/etaf-shell -L $(PROVIDER_ROOT)/etaf-ui
LOAD_PATH += -L $(PROVIDER_ROOT)/ebox -L $(PROVIDER_ROOT)/etaf-text-metrics -L $(PROVIDER_ROOT)/ecss -L $(PROVIDER_ROOT)/etaf-db
SOURCES = lisp/etaf-agenda-i18n-locales.el lisp/etaf-agenda-i18n.el lisp/etaf-agenda-theme.el lisp/etaf-agenda-layout.el
SOURCES += lisp/etaf-agenda-date.el lisp/etaf-agenda-parse.el lisp/etaf-agenda-store.el
SOURCES += lisp/etaf-agenda-query.el lisp/etaf-agenda-query-views.el
SOURCES += lisp/etaf-agenda-model.el lisp/etaf-agenda-model-nav.el lisp/etaf-agenda-model-ops.el
SOURCES += lisp/etaf-agenda-model-capture.el lisp/etaf-agenda-model-draft.el
SOURCES += lisp/etaf-agenda-keys.el lisp/etaf-agenda-views-atoms.el lisp/etaf-agenda-views-capture.el
SOURCES += lisp/etaf-agenda-views-today.el lisp/etaf-agenda-views-cal-cells.el lisp/etaf-agenda-views-calendar.el
SOURCES += lisp/etaf-agenda-views-list.el lisp/etaf-agenda-views-habits.el
SOURCES += lisp/etaf-agenda-views-chrome.el lisp/etaf-agenda-views-inspector.el lisp/etaf-agenda-views.el
SOURCES += lisp/etaf-agenda-prompts.el lisp/etaf-agenda-commands.el lisp/etaf-agenda-app.el
SOURCES += etaf-agenda.el

.PHONY: compile load check clean structure-check setup-hooks acceptance api-check test

compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		--eval '(require (quote cl-lib))' \
		--eval '(unless (cl-every (function byte-compile-file) (quote ($(foreach file,$(SOURCES),"$(file)")))) (kill-emacs 1))'

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(require (quote etaf-agenda))' --eval '(princ "etaf-agenda load OK\n")'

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

clean:
	rm -f *.elc lisp/*.elc tests/*.elc

test: acceptance
