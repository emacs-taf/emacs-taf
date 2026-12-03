# Makefile for etaf-browser-webview native dynamic module
#
# Native multi-process OS WebViews mounted inside egfx native containers:
# - macOS:   WKWebView (WebKit.framework)
# - Linux:   WebKitGTK (runtime dlopen libwebkit2gtk-4.1.so.0, zero -dev headers)
# - Windows: Edge WebView2 (pure C COM + runtime loader / Registry discovery)
#
# Copyright (C) 2026 ETAF contributors
# SPDX-License-Identifier: GPL-3.0-or-later

ifeq ($(OS),Windows_NT)
    UNAME := Windows
else
    UNAME := $(shell uname -s 2>/dev/null || echo Unknown)
endif

PROFILE ?= portable
PORTABLE ?= 0
ARCH ?=
EMACS ?= emacs
CC ?= cc

BASE_CFLAGS := -std=c11 -Wall -Wextra
ifneq ($(UNAME),Windows)
    BASE_CFLAGS += -fPIC
endif

ifeq ($(PROFILE),portable)
    OPT_CFLAGS := -O2
else ifeq ($(PROFILE),native)
    OPT_CFLAGS := -O3 -march=native
else ifeq ($(PROFILE),debug)
    OPT_CFLAGS := -O0 -g3
else
    $(error Unknown PROFILE '$(PROFILE)')
endif

CFLAGS := $(BASE_CFLAGS) $(OPT_CFLAGS)
OBJ_DIR := build

EGFX_INCLUDE ?= $(firstword $(wildcard ../../../libs/egfx/native/include ../../libs/egfx/native/include ../../egfx/native/include ../egfx/native/include))

ifeq ($(UNAME),Darwin)
    MODULE_EXT := dylib
    BACKEND_SRC := etaf_webview_macos.m
    BACKEND_OBJ := $(OBJ_DIR)/etaf_webview_macos.o
    BACKEND_CFLAGS := -fobjc-arc
    LDFLAGS := -shared -Wl,-install_name,etaf-browser-webview.dylib \
               -framework Cocoa -framework WebKit -framework Foundation
    ifeq ($(PORTABLE),1)
        CFLAGS += -mmacosx-version-min=12.0
        LDFLAGS += -mmacosx-version-min=12.0
    endif
    ifneq ($(strip $(ARCH)),)
        CFLAGS += -arch $(ARCH)
        LDFLAGS += -arch $(ARCH)
    endif
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../Resources/include" invocation-directory) (expand-file-name "../../../include" invocation-directory) "/Applications/Emacs.app/Contents/Resources/include" "/opt/homebrew/include" "/usr/local/include" "/usr/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else ifeq ($(UNAME),Linux)
    MODULE_EXT := so
    BACKEND_SRC := etaf_webview_linux.c
    BACKEND_OBJ := $(OBJ_DIR)/etaf_webview_linux.o
    BACKEND_CFLAGS :=
    LDFLAGS := -shared -ldl -lpthread
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) "/usr/include" "/usr/local/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else ifeq ($(UNAME),Windows)
    CC := gcc
    MODULE_EXT := dll
    BACKEND_SRC := etaf_webview_win32.c
    BACKEND_OBJ := $(OBJ_DIR)/etaf_webview_win32.o
    BACKEND_CFLAGS :=
    LDFLAGS := -shared -luser32 -lole32 -ladvapi32 -lshlwapi
    ifeq ($(PORTABLE),1)
        LDFLAGS := -static-libgcc $(LDFLAGS)
    endif
    ifneq ($(strip $(EMACS_ROOT)),)
        EMACS_INCLUDE ?= $(EMACS_ROOT)/include
    endif
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) (expand-file-name "../../../../include" data-directory))))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else
    MODULE_EXT := so
    BACKEND_SRC := etaf_webview_stub.c
    BACKEND_OBJ := $(OBJ_DIR)/etaf_webview_stub.o
    BACKEND_CFLAGS :=
    LDFLAGS := -shared
endif

INC_FLAGS := -I.
ifneq ($(strip $(EGFX_INCLUDE)),)
    INC_FLAGS += -I$(EGFX_INCLUDE)
endif
ifneq ($(strip $(EMACS_INCLUDE)),)
    INC_FLAGS += -I$(EMACS_INCLUDE)
endif

MODULE := etaf-browser-webview.$(MODULE_EXT)
OBJS := $(OBJ_DIR)/etaf_webview_module.o $(BACKEND_OBJ)

.PHONY: all clean

all: $(MODULE)

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(OBJ_DIR)/etaf_webview_module.o: etaf_webview_module.c etaf_webview_internal.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INC_FLAGS) -c $< -o $@

$(BACKEND_OBJ): $(BACKEND_SRC) etaf_webview_internal.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INC_FLAGS) $(BACKEND_CFLAGS) -c $< -o $@

$(MODULE): $(OBJS)
	$(CC) $(OBJS) $(LDFLAGS) -o $@
	@echo "Built $@"

clean:
	rm -rf $(OBJ_DIR) etaf-browser-webview.dylib etaf-browser-webview.so etaf-browser-webview.dll *.o
