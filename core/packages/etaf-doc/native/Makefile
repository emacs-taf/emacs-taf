# Makefile for etaf-doc native QuickJS typesetting module
#
# SPDX-License-Identifier: GPL-3.0-or-later
# Build architecture inspired by LuciusChen/pele.el (https://github.com/LuciusChen/pele.el).

ifeq ($(OS),Windows_NT)
UNAME_S := Windows
else
RAW_UNAME_S := $(shell uname -s 2>/dev/null || echo Unknown)
ifneq (,$(filter MINGW% MSYS% CYGWIN%,$(RAW_UNAME_S)))
UNAME_S := Windows
else
UNAME_S := $(RAW_UNAME_S)
endif
endif

ifeq ($(UNAME_S),Windows)
EMACS ?= emacs.exe
ifeq ($(origin CC),default)
CC := gcc
endif
else
EMACS ?= emacs
CC ?= cc
endif

PYTHON ?= python3

MODULE_SUFFIX ?= $(shell $(EMACS) -Q --batch --eval '(princ (or module-file-suffix ".so"))' 2>/dev/null)
ifeq ($(strip $(MODULE_SUFFIX)),)
ifeq ($(UNAME_S),Darwin)
MODULE_SUFFIX := .dylib
else ifeq ($(UNAME_S),Windows)
MODULE_SUFFIX := .dll
else
MODULE_SUFFIX := .so
endif
endif

ifneq ($(strip $(EMACS_ROOT)),)
EMACS_INCLUDE ?= $(EMACS_ROOT)/include
endif
EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(princ (file-name-directory (or (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) "/Applications/Emacs.app/Contents/Resources/include" "/opt/homebrew/include" "/usr/local/include" "/usr/include")) "./emacs-module.h")))' 2>/dev/null)

MODULE := etaf-doc-typeset-native$(MODULE_SUFFIX)

ifeq ($(UNAME_S),Windows)
PANGO_CFLAGS :=
PANGO_LIBS :=
else
PANGO_PACKAGES := pangocairo
ifeq ($(UNAME_S),Linux)
PANGO_PACKAGES += pangofc fontconfig
endif
PANGO_CFLAGS := $(shell pkg-config --cflags $(PANGO_PACKAGES) 2>/dev/null)
PANGO_LIBS := $(shell pkg-config --libs $(PANGO_PACKAGES) 2>/dev/null)
endif

TEXT_BACKEND ?= auto
PORTABLE ?= 0
ARCH ?=
FONT_BACKEND := $(TEXT_BACKEND)
ifeq ($(FONT_BACKEND),auto)
ifeq ($(UNAME_S),Darwin)
FONT_BACKEND := coretext
else ifeq ($(UNAME_S),Windows)
FONT_BACKEND := gdi
else ifeq ($(PORTABLE),1)
FONT_BACKEND := pango-dlopen
else ifneq ($(strip $(PANGO_LIBS)),)
FONT_BACKEND := pango
else
FONT_BACKEND := estimate
endif
endif

CPPFLAGS += -D_GNU_SOURCE -DCONFIG_VERSION='"2026-06-04"' -isystem vendor/quickjs -Ibuild -I$(EMACS_INCLUDE)
CFLAGS ?= -O2
ifeq ($(UNAME_S),Windows)
CFLAGS += -std=gnu11 -fvisibility=hidden
else
CFLAGS += -std=gnu11 -fPIC -fvisibility=hidden -pthread
endif
ifeq ($(UNAME_S),Darwin)
ifeq ($(PORTABLE),1)
CFLAGS += -mmacosx-version-min=12.0
LDFLAGS += -mmacosx-version-min=12.0
endif
ifneq ($(strip $(ARCH)),)
CFLAGS += -arch $(ARCH)
LDFLAGS += -arch $(ARCH)
endif
endif

CORE := quickjs dtoa libregexp libunicode cutils
OBJECTS := $(addprefix build/,$(addsuffix .o,$(CORE))) build/bundles.o build/etaf_doc_typeset.o

ifeq ($(FONT_BACKEND),pango-dlopen)
CPPFLAGS += -DETAF_DOC_USE_PANGO_DLOPEN
LDLIBS += -ldl
else ifeq ($(FONT_BACKEND),pango)
ifeq ($(strip $(PANGO_LIBS)),)
$(error Pango not found: install the pangocairo development package or build with TEXT_BACKEND=pango-dlopen)
endif
CPPFLAGS += -DETAF_DOC_USE_PANGO $(PANGO_CFLAGS)
LDLIBS += $(PANGO_LIBS)
ifeq ($(UNAME_S),Linux)
CPPFLAGS += -DETAF_DOC_USE_FONTCONFIG
endif
else ifeq ($(FONT_BACKEND),coretext)
ifneq ($(UNAME_S),Darwin)
$(error Core Text is only available on macOS)
endif
CPPFLAGS += -DETAF_DOC_USE_CORETEXT
LDLIBS += -framework CoreText -framework CoreFoundation
else ifeq ($(FONT_BACKEND),gdi)
ifneq ($(UNAME_S),Windows)
$(error Win32 GDI is only available on Windows)
endif
CPPFLAGS += -DETAF_DOC_USE_WIN32_GDI
LDLIBS += -lgdi32
else ifneq ($(FONT_BACKEND),estimate)
$(error Unknown TEXT_BACKEND: $(TEXT_BACKEND))
endif

ifeq ($(UNAME_S),Darwin)
SHARED_FLAGS := -dynamiclib
THREAD_LIBS := -pthread
else ifeq ($(UNAME_S),Windows)
SHARED_FLAGS := -shared -static-libgcc
THREAD_LIBS := -Wl,-Bstatic -lpthread -Wl,-Bdynamic
else
SHARED_FLAGS := -shared
THREAD_LIBS := -pthread
endif

.PHONY: all clean info vendor
all: $(MODULE)

vendor:
	$(PYTHON) fetch-vendor.py

VENDOR_STAMP := build/.vendor-stamp

$(VENDOR_STAMP): vendor-lock.json fetch-vendor.py | build
	$(PYTHON) fetch-vendor.py
	@touch $@

vendor/pele/pele.global.js vendor/mathjax/mathjax-tex-svg.global.js $(addprefix vendor/quickjs/,$(addsuffix .c,$(CORE))): $(VENDOR_STAMP)
	@test -f $@ || $(PYTHON) fetch-vendor.py

build:
	mkdir -p build

build/bundles.h build/bundles.c: vendor/pele/pele.global.js vendor/mathjax/mathjax-tex-svg.global.js bridge.js embed.py | build
	$(PYTHON) embed.py build/bundles.h build/bundles.c vendor/pele/pele.global.js vendor/mathjax/mathjax-tex-svg.global.js bridge.js

build/%.o: vendor/quickjs/%.c | build
	$(CC) $(CPPFLAGS) $(CFLAGS) -c $< -o $@

build/bundles.o: build/bundles.c build/bundles.h | build
	$(CC) $(CPPFLAGS) $(CFLAGS) -c $< -o $@

build/etaf_doc_typeset.o: etaf_doc_typeset.c build/bundles.h Makefile
	$(CC) $(CPPFLAGS) $(CFLAGS) -Wall -Wextra -Werror -c $< -o $@

$(MODULE): $(OBJECTS)
	$(CC) $(SHARED_FLAGS) $(LDFLAGS) -o $@ $(OBJECTS) $(LDLIBS) -lm $(THREAD_LIBS)
	@echo "Built $@ (text backend: $(FONT_BACKEND))"

clean:
	rm -rf build etaf-doc-typeset-native.so etaf-doc-typeset-native.dylib etaf-doc-typeset-native.dll

info:
	@echo "CC: $(CC)"
	@echo "EMACS_INCLUDE: $(EMACS_INCLUDE)"
	@echo "FONT_BACKEND: $(FONT_BACKEND)"
	@echo "MODULE: $(MODULE)"
