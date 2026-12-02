# Makefile for egfx-core native dynamic module (physically layered L0/L1)
#
# Physical boundary enforcement at compile time:
# - core/*      compiles with ONLY -Icore -Iinclude (-I$(EMACS_INCLUDE))
# - providers/* compiles with ONLY -Iinclude -Iproviders (NO core, NO emacs-module.h)
#
# Native GPU backends (zero OpenGL / WGL / EGL):
# - macOS:   Metal (CAMetalLayer + MSL)
# - Windows: Direct3D 11 + DXGI Flip Model + DirectComposition (HLSL SM 5.0)
# - Linux:   Vulkan 1.0+ WSI (X11 + Wayland, offline SPIR-V, runtime libvulkan)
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
CXX ?= c++
GLSLC ?= glslc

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
else ifeq ($(PROFILE),sanitize)
    OPT_CFLAGS := -O1 -g3 -fno-omit-frame-pointer -fsanitize=address,undefined
else
    $(error Unknown PROFILE '$(PROFILE)')
endif

CFLAGS := $(BASE_CFLAGS) $(OPT_CFLAGS)
CXXFLAGS := -std=c++17 -fno-exceptions -fno-rtti -Wall -Wextra $(OPT_CFLAGS)
OBJ_DIR := build

CORE_C_SRCS := core/egfx_module.c core/egfx_dispatch.c
PROV_C_SRCS := \
    providers/egfx_providers_init.c \
    providers/egfx_platform_common.c \
    providers/egfx_provider_pixels.c \
    providers/egfx_provider_2d.c

TEXT_CC := $(CC)

ifeq ($(UNAME),Darwin)
    MODULE_EXT := dylib
    HOST_OBJ := $(OBJ_DIR)/core_host_macos.o
    HOST_SRC := core/egfx_host_macos.m
    HOST_CFLAGS := -fobjc-arc
    TEXT_OBJ := $(OBJ_DIR)/prov_text_macos.o
    TEXT_SRC := providers/egfx_text_macos.m
    TEXT_CFLAGS := $(CFLAGS) -fobjc-arc
    EXTRA_PROV_OBJS := $(OBJ_DIR)/prov_metal_macos.o
    LDFLAGS := -shared -Wl,-install_name,egfx-core.dylib \
               -framework Cocoa -framework QuartzCore -framework Metal \
               -framework CoreText -framework CoreGraphics -framework ImageIO -lm
    ifeq ($(PORTABLE),1)
        CFLAGS += -mmacosx-version-min=12.0
        TEXT_CFLAGS += -mmacosx-version-min=12.0
        LDFLAGS += -mmacosx-version-min=12.0
    endif
    ifneq ($(strip $(ARCH)),)
        CFLAGS += -arch $(ARCH)
        TEXT_CFLAGS += -arch $(ARCH)
        LDFLAGS += -arch $(ARCH)
    endif
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../Resources/include" invocation-directory) (expand-file-name "../../../include" invocation-directory) "/Applications/Emacs.app/Contents/Resources/include" "/opt/homebrew/include" "/usr/local/include" "/usr/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else ifeq ($(UNAME),Linux)
    MODULE_EXT := so
    HOST_OBJ := $(OBJ_DIR)/core_host_linux.o
    HOST_SRC := core/egfx_host_linux.c
    HOST_CFLAGS :=
    TEXT_OBJ := $(OBJ_DIR)/prov_text_linux.o
    TEXT_SRC := providers/egfx_text_linux.c
    TEXT_CFLAGS := $(CFLAGS)
    EXTRA_PROV_OBJS := $(OBJ_DIR)/prov_vulkan_linux.o
    LDFLAGS := -shared -ldl -lpthread -lrt -lm
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) "/usr/include" "/usr/local/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else ifeq ($(UNAME),Windows)
    CC := gcc
    CXX := g++
    MODULE_EXT := dll
    HOST_OBJ := $(OBJ_DIR)/core_host_win32.o
    HOST_SRC := core/egfx_host_win32.c
    HOST_CFLAGS :=
    TEXT_CC := $(CXX)
    TEXT_OBJ := $(OBJ_DIR)/prov_text_win32.o
    TEXT_SRC := providers/egfx_text_win32.cpp
    TEXT_CFLAGS := $(CXXFLAGS)
    EXTRA_PROV_OBJS := $(OBJ_DIR)/prov_d3d11_win32.o
    LDFLAGS := -shared -lgdi32 -luser32 -lole32 -ld3d11 -ldxgi
    ifeq ($(PORTABLE),1)
        LDFLAGS := -static-libgcc $(LDFLAGS)
    endif
    ifneq ($(strip $(EMACS_ROOT)),)
        EMACS_INCLUDE ?= $(EMACS_ROOT)/include
    endif
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) (expand-file-name "../../../../include" data-directory))))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else
    MODULE_EXT := so
    HOST_OBJ := $(OBJ_DIR)/core_host_stub.o
    HOST_SRC := core/egfx_host_stub.c
    HOST_CFLAGS :=
    TEXT_OBJ := $(OBJ_DIR)/prov_text_stub.o
    TEXT_SRC := providers/egfx_text_stub.c
    TEXT_CFLAGS := $(CFLAGS)
    EXTRA_PROV_OBJS := $(OBJ_DIR)/prov_gpu_stub.o
    LDFLAGS := -shared -lpthread -lm
endif

CORE_INC := -Icore -Iinclude
ifneq ($(strip $(EMACS_INCLUDE)),)
    CORE_INC += -I$(EMACS_INCLUDE)
    ifeq ($(PORTABLE),0)
        HAS_CANVAS := $(shell grep -q "canvas_data" "$(EMACS_INCLUDE)/emacs-module.h" 2>/dev/null && echo 1 || echo 0)
        ifeq ($(HAS_CANVAS),1)
            CORE_INC += -DEGFX_EMACS_HAS_CANVAS=1
        endif
    endif
endif

# L1 providers MUST NOT see core/ or emacs-module.h.
PROV_INC := -Iinclude -Iproviders

CORE_OBJS := $(patsubst core/%.c,$(OBJ_DIR)/core_%.o,$(CORE_C_SRCS)) $(HOST_OBJ)
PROV_OBJS := $(patsubst providers/%.c,$(OBJ_DIR)/prov_%.o,$(PROV_C_SRCS)) $(TEXT_OBJ) $(EXTRA_PROV_OBJS)
ALL_OBJS  := $(CORE_OBJS) $(PROV_OBJS)

MODULE := egfx-core.$(MODULE_EXT)

.PHONY: all clean shaders

all: $(MODULE)

shaders:
	GLSLC="$(GLSLC)" python3 shaders/compile-spv.py

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(OBJ_DIR)/core_%.o: core/%.c core/egfx_internal.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(CORE_INC) -c $< -o $@

$(HOST_OBJ): $(HOST_SRC) core/egfx_internal.h include/egfx_abi.h include/egfx_vk_mini.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(CORE_INC) $(HOST_CFLAGS) -c $< -o $@

$(OBJ_DIR)/prov_%.o: providers/%.c providers/egfx_providers_internal.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(PROV_INC) -c $< -o $@

$(OBJ_DIR)/prov_vulkan_linux.o: providers/egfx_vulkan_linux.c providers/egfx_providers_internal.h providers/egfx_vk_spv.h include/egfx_abi.h include/egfx_vk_mini.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(PROV_INC) -c $< -o $@

$(OBJ_DIR)/prov_d3d11_win32.o: providers/egfx_d3d11_win32.c providers/egfx_providers_internal.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(PROV_INC) -c $< -o $@

$(OBJ_DIR)/prov_gpu_stub.o: providers/egfx_gpu_stub.c providers/egfx_providers_internal.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(PROV_INC) -c $< -o $@

$(TEXT_OBJ): $(TEXT_SRC) providers/egfx_providers_internal.h include/egfx_abi.h | $(OBJ_DIR)
	$(TEXT_CC) $(TEXT_CFLAGS) $(PROV_INC) -c $< -o $@

$(OBJ_DIR)/prov_metal_macos.o: providers/egfx_metal_macos.m providers/egfx_providers_internal.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(TEXT_CFLAGS) $(PROV_INC) -c $< -o $@

$(MODULE): $(ALL_OBJS)
	$(CC) $(ALL_OBJS) $(LDFLAGS) -o $@
	@echo "Built $@"

clean:
	rm -rf $(OBJ_DIR) egfx-core.dylib egfx-core.so egfx-core.dll *.o
