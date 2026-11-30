.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
LOAD_PATH := -L . -L lisp -L tests
SOURCES := lisp/egfx-core.el lisp/egfx-anchor.el lisp/egfx-fallback.el \
           lisp/egfx-occlusion.el lisp/egfx-input.el lisp/egfx-sync.el \
           lisp/egfx-surface.el lisp/egfx-2d.el lisp/egfx-canvas.el \
           lisp/egfx-scene.el egfx.el

.PHONY: all compile check clean native-build structure-check setup-hooks acceptance api-check test

all: check

compile: clean
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)

native-build:
	$(MAKE) -C native PROFILE=portable

check: structure-check compile acceptance api-check

test: acceptance

clean:
	rm -f *.elc lisp/*.elc tests/*.elc examples/*.elc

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
	$(EMACS) -Q --batch -L . --eval '(setq load-prefer-newer t)' -l ../../../scripts/check-api.el
