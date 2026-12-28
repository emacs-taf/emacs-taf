.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
LOAD_PATH = -L . -L lisp -L tests -L ../etaf -L ../ebox -L ../ekp -L ../ecss
SOURCES = lisp/etaf-doc-frontmatter.el lisp/etaf-doc-span.el lisp/etaf-doc-theme.el lisp/etaf-doc-components.el
SOURCES += lisp/etaf-doc-markdown-syntax.el lisp/etaf-doc-markdown-inline.el lisp/etaf-doc-markdown-parse.el
SOURCES += lisp/etaf-doc-highlight-lex.el lisp/etaf-doc-highlight.el
SOURCES += lisp/etaf-doc-markdown-inline-view.el lisp/etaf-doc-markdown-code.el lisp/etaf-doc-markdown-table.el lisp/etaf-doc-markdown.el
SOURCES += lisp/etaf-doc-svg.el lisp/etaf-doc-cache.el lisp/etaf-doc-qrcode.el lisp/etaf-doc-typeset.el lisp/etaf-doc-typeset-figure.el
SOURCES += lisp/etaf-doc-assets.el lisp/etaf-doc-protocol.el lisp/etaf-doc-registry.el lisp/etaf-doc-widgets.el
SOURCES += lisp/etaf-doc-ctx.el lisp/etaf-doc-table.el lisp/etaf-doc-outline.el lisp/etaf-doc-live.el
SOURCES += lisp/etaf-doc-nodes-layout.el lisp/etaf-doc-nodes-collections.el lisp/etaf-doc-nodes-interactive.el
SOURCES += lisp/etaf-doc-widgets-viz.el lisp/etaf-doc-widgets-live.el
SOURCES += lisp/etaf-doc-catalog-base.el lisp/etaf-doc-catalog-containers.el lisp/etaf-doc-catalog-widgets.el lisp/etaf-doc-catalog.el
SOURCES += etaf-doc.el

.PHONY: all compile load check clean native-build native-clean structure-check setup-hooks acceptance api-check test

all: check

native-build:
	$(MAKE) -C native EMACS="$(EMACS)"

native-clean:
	$(MAKE) -C native clean

compile: clean
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval "(setq load-prefer-newer t byte-compile-error-on-warn t byte-compile-warnings '(not obsolete))" \
		--eval "(load-file \"etaf-doc.el\")" \
		--eval "(dolist (file '($(foreach file,$(SOURCES),\"$(file)\"))) (unless (byte-compile-file file) (error \"Compilation failed: %s\" file)))"

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval "(setq load-prefer-newer t)" --eval "(require 'etaf-doc)" --eval "(princ \"ETAF Doc load OK\\n\")"

structure-check:
	@test -f ../../../scripts/check-repository.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	python3 ../../../scripts/check-repository.py --root . --skip-api

setup-hooks:
	@echo "jj does not run Git hooks; the container's 'make setup-hooks' explains what to check."

acceptance:
	@test -f ../../../scripts/run-acceptance.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	python3 ../../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"

api-check:
	@test -f ../../../scripts/check-api.el || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	$(EMACS) -Q --batch -L . $(API_PROVIDER_PATH) --eval '(setq load-prefer-newer t)' -l ../../../scripts/check-api.el
API_PROVIDER_PATH = -L ../ecss -L ../ebox -L ../ekp -L ../etaf

check: structure-check compile acceptance api-check

test: acceptance

clean:
	rm -f *.elc lisp/*.elc tests/*.elc
