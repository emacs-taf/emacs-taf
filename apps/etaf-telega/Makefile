.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs

# Providers live beside the application (standalone) or two levels up (workspace).
# Providers are siblings in the workspace and in a standalone clone;
# override PROVIDER_ROOT to pin another checkout.
PROVIDER_ROOT ?= $(if $(wildcard ../../core/packages/etaf),../../core/packages,$(if $(wildcard ../etaf/etaf.el),..,../..))

LOAD_PATH = -L . -L lisp -L tests -L $(PROVIDER_ROOT)/etaf -L $(PROVIDER_ROOT)/etaf-anim -L $(PROVIDER_ROOT)/etaf-data -L $(PROVIDER_ROOT)/etaf-media -L $(PROVIDER_ROOT)/etaf-ui -L $(PROVIDER_ROOT)/etaf-shell \
            -L $(PROVIDER_ROOT)/ebox -L $(PROVIDER_ROOT)/etaf-text-metrics -L $(PROVIDER_ROOT)/ecss

SOURCES = lisp/etaf-telega-theme.el lisp/etaf-telega-account.el lisp/etaf-telega-model.el \
          lisp/etaf-telega-backend-proto.el lisp/etaf-telega-backend-extract.el \
          lisp/etaf-telega-backend-fake.el lisp/etaf-telega-backend-telega.el \
          lisp/etaf-telega-backend-telega-ops.el lisp/etaf-telega-backend-telega-ext.el \
          lisp/etaf-telega-backend.el lisp/etaf-telega-format.el lisp/etaf-telega-rich.el \
          lisp/etaf-telega-views-list.el lisp/etaf-telega-views-chat.el \
          lisp/etaf-telega-views-details.el lisp/etaf-telega-views.el \
          lisp/etaf-telega-runtime.el lisp/etaf-telega-compose.el \
          lisp/etaf-telega-nav.el lisp/etaf-telega-actions.el lisp/etaf-telega-app.el \
          etaf-telega.el

.PHONY: compile load test check structure-check clean acceptance api-check setup-hooks

compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		--eval '(unless (file-exists-p "$(PROVIDER_ROOT)/etaf/etaf.el") (error "找不到 ETAF 检出（应为 ../etaf 或 --PROVIDER_ROOT 指定）"))' \
		--eval '(dolist (file (list $(foreach file,$(SOURCES),"$(file)"))) (unless (byte-compile-file file) (kill-emacs 1)))'

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(require (quote etaf-telega))' \
		--eval '(princ "etaf-telega load OK\n")'

test: acceptance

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
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(setq load-prefer-newer t)' -l ../../scripts/check-api.el

check: structure-check compile acceptance api-check

structure-check:
	@test -f ../../scripts/check-repository.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C apps/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	python3 ../../scripts/check-repository.py --root . --skip-api

setup-hooks:
	@echo "jj does not run Git hooks; the container's 'make setup-hooks' explains what to check."

clean:
	rm -f *.elc lisp/*.elc tests/*.elc
