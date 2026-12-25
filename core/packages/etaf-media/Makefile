.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
EGFX_DIR ?= $(firstword $(wildcard ../../../../emacs-gfx/packages/egfx ../egfx))
LOAD_PATH = -L . -L lisp -L tests $(if $(EGFX_DIR),-L $(EGFX_DIR)) -L ../etaf -L ../ebox -L ../ekp -L ../ecss
SOURCES = \
	lisp/etaf-media-source.el \
	lisp/etaf-media-mpv-gpu.el \
	lisp/etaf-media-probe.el \
	lisp/etaf-media-artwork.el \
	lisp/etaf-media-audio.el \
	lisp/etaf-media-mpv.el \
	lisp/etaf-media-session.el \
	lisp/etaf-media-anim-decode.el \
	lisp/etaf-media-anim-backends.el \
	lisp/etaf-media-animation.el \
	lisp/etaf-media-video-render.el \
	lisp/etaf-media-video.el \
	lisp/etaf-media-pip.el \
	lisp/etaf-media-fullscreen.el \
	lisp/etaf-media-controls.el \
	lisp/etaf-media-viewer-theme.el \
	lisp/etaf-media-transport.el \
	lisp/etaf-media-viewer.el \
	lisp/etaf-media-browser.el \
	lisp/etaf-media-card-parts.el \
	lisp/etaf-media-card.el \
	lisp/etaf-media-workbench.el \
	lisp/etaf-media-workbench-views.el \
	lisp/etaf-media-image-cache.el \
	lisp/etaf-media-history.el \
	lisp/etaf-media-pip-kit.el \
	etaf-media.el

.PHONY: all compile load check clean structure-check setup-hooks acceptance api-check test

all: check

compile: clean
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval "(setq load-prefer-newer t byte-compile-error-on-warn t byte-compile-warnings '(not obsolete))" \
		--eval "(load-file \"etaf-media.el\")" \
		--eval "(dolist (file '($(foreach file,$(SOURCES),\"$(file)\"))) (unless (byte-compile-file file) (error \"Compilation failed: %s\" file)))"

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval "(setq load-prefer-newer t)" --eval "(require 'etaf-media)" --eval "(princ \"ETAF Media load OK\\n\")"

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
API_PROVIDER_PATH = -L ../ecss -L ../ebox -L ../ekp -L ../etaf $(if $(EGFX_DIR),-L $(EGFX_DIR))

check: structure-check compile acceptance api-check

test: acceptance

clean:
	rm -f *.elc lisp/*.elc tests/*.elc
