.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
PROVIDERS = -L ../etaf -L ../etaf-anim -L ../etaf-data -L ../etaf-db -L ../etaf-ui -L ../etaf-shell -L ../etaf-posframe -L ../etaf-ext -L ../ebox -L ../etaf-text-metrics -L ../ecss
LOAD_PATH = -L . -L lisp -L tests $(PROVIDERS)
SOURCES = \
	lisp/etaf-export-snapshot.el \
	lisp/etaf-export-svg.el \
	lisp/etaf-export-pdf.el \
	lisp/etaf-export-ui.el \
	etaf-export.el

.PHONY: all compile load test check clean structure-check setup-hooks acceptance api-check

all: check

compile: clean
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval "(setq load-prefer-newer t byte-compile-error-on-warn t byte-compile-warnings '(not obsolete))" \
		--eval "(dolist (f '($(foreach f,$(SOURCES),\"$(f)\" ))) (load-file f) (unless (byte-compile-file f) (error \"Compilation failed: %s\" f)))"

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(setq load-prefer-newer t)' \
		--eval '(require (quote etaf-export))' \
		--eval '(princ "etaf-export load OK\n")'

acceptance:
	@test -f ../../../scripts/run-acceptance.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	python3 ../../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"

test: acceptance

structure-check:
	@test -f ../../../scripts/check-repository.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	python3 ../../../scripts/check-repository.py --root . --skip-api

setup-hooks:
	@echo "jj does not run Git hooks; the container's 'make setup-hooks' explains what to check."

api-check:
	@test -f ../../../scripts/check-api.el || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	$(EMACS) -Q --batch -L . $(API_PROVIDER_PATH) --eval '(setq load-prefer-newer t)' -l ../../../scripts/check-api.el
API_PROVIDER_PATH = -L ../ecss -L ../ebox -L ../etaf-text-metrics -L ../etaf -L ../etaf-anim -L ../etaf-data -L ../etaf-db -L ../etaf-ui -L ../etaf-shell -L ../etaf-posframe -L ../etaf-ext

check: structure-check compile acceptance api-check

clean:
	rm -f *.elc lisp/*.elc tests/*.elc
