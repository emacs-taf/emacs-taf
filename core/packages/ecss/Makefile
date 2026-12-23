.DEFAULT_GOAL := check
.NOTPARALLEL:
# Makefile for the ecss library.

EMACS ?= emacs
LOADPATH = -L . -L lisp -L tests
PACKAGE_LINT_LOAD_EXTRA ?=
SRC = lisp/ecss-selector-parse.el lisp/ecss-selector.el lisp/ecss-schema.el lisp/ecss-stylesheet.el lisp/ecss-computed.el lisp/ecss-cascade.el lisp/ecss-file.el ecss.el
TESTS = $(wildcard tests/*-tests.el)

.PHONY: compile compile-all checkdoc package-lint check clean diff-check

compile: clean
	$(EMACS) -Q --batch $(LOADPATH) \
	  --eval '(setq byte-compile-error-on-warn t byte-compile-warnings (quote (not obsolete)))' \
	  -f batch-byte-compile $(SRC)

compile-all: clean
	$(EMACS) -Q --batch $(LOADPATH) \
	  --eval '(setq byte-compile-error-on-warn t byte-compile-warnings (quote (not obsolete)))' \
	  -f batch-byte-compile $(SRC) $(TESTS)

checkdoc:
	$(EMACS) -Q --batch $(LOADPATH) \
	  --eval '(progn (require (quote cl-lib)) (require (quote checkdoc)) \
	    (cl-letf (((symbol-function (quote display-warning)) \
	               (lambda (_type message &rest _args) (error "%s" message)))) \
	      (dolist (file (quote ("lisp/ecss-selector-parse.el" "lisp/ecss-selector.el" "lisp/ecss-schema.el" "lisp/ecss-stylesheet.el" "lisp/ecss-computed.el" "lisp/ecss-cascade.el" "lisp/ecss-file.el" "ecss.el"))) \
	        (checkdoc-file file))))'

package-lint:
	$(EMACS) -Q --batch $(LOADPATH) $(PACKAGE_LINT_LOAD_EXTRA) \
	  --eval '(progn (require (quote package-lint)) \
	    (setq package-lint-main-file "ecss.el") \
	    (dolist (file (quote ("lisp/ecss-selector-parse.el" "lisp/ecss-selector.el" "lisp/ecss-schema.el" "lisp/ecss-stylesheet.el" "lisp/ecss-computed.el" "lisp/ecss-cascade.el" "lisp/ecss-file.el" "ecss.el"))) \
	      (with-current-buffer (find-file-noselect file) \
	        (let ((issues (package-lint-buffer))) \
	          (when issues (error "package-lint failed for %s: %S" file issues))))))'

diff-check:
	git diff --check

check: structure-check compile acceptance api-check

clean:
	rm -f *.elc lisp/*.elc tests/*.elc

.PHONY: structure-check setup-hooks
structure-check:
	@test -f ../../../scripts/check-repository.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	python3 ../../../scripts/check-repository.py --root . --skip-api
setup-hooks:
	@echo "jj does not run Git hooks; the container's 'make setup-hooks' explains what to check."

.PHONY: acceptance
acceptance:
	@test -f ../../../scripts/run-acceptance.py || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	python3 ../../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"

.PHONY: api-check
api-check:
	@test -f ../../../scripts/check-api.el || { \
	  echo "This is a read-only package projection; run shared checks from the emacs-taf monorepo:"; \
	  echo "  make -C core/packages/$(notdir $(CURDIR)) check"; \
	  exit 2; }
	$(EMACS) -Q --batch -L . $(API_PROVIDER_PATH) --eval '(setq load-prefer-newer t)' -l ../../../scripts/check-api.el
API_PROVIDER_PATH =

.PHONY: test
test: acceptance
