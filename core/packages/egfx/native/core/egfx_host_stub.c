/* egfx_host_stub.c --- Stub platform host for unsupported OS targets  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_internal.h"
#include <string.h>

void
egfx_host_get_caps (egfx_platform_caps_t *out)
{
	if (!out)
		return;
	memset(out, 0, sizeof *out);
	out->platform = EGFX_PLATFORM_UNKNOWN;
	out->platform_name = "unknown";
	out->display_name = "none";
	out->gpu_api_name = "none";
}

bool egfx_host_platform_available (void) { return false; }
bool egfx_host_native_container_available (void) { return false; }
egfx_host_t *egfx_host_create (egfx_surface_t *surf) { (void) surf; return NULL; }
bool egfx_host_configure (egfx_host_t *host, uint64_t wid, const char *title,
                          double ox, double oy, double cw, double ch, bool is_child,
                          const egfx_surface_config_t *cfg)
{
	(void) host; (void) wid; (void) title; (void) ox; (void) oy;
	(void) cw; (void) ch; (void) is_child; (void) cfg;
	return false;
}
void egfx_host_request_redraw (egfx_host_t *host) { (void) host; }
void egfx_host_set_cursor (egfx_host_t *host, int cursor_kind) { (void) host; (void) cursor_kind; }
bool egfx_host_run_on_gpu (egfx_host_t *host, bool (*fn)(void *), void *ctx)
{
	(void) host; (void) fn; (void) ctx;
	return false;
}
bool egfx_host_grab_rgba (egfx_host_t *host, int w, int h, uint8_t *dst)
{
	(void) host; (void) w; (void) h; (void) dst;
	return false;
}
bool egfx_host_get_raw_handle (egfx_host_t *host, egfx_raw_window_handle_t *out)
{
	(void) host; (void) out;
	return false;
}
void egfx_host_destroy (egfx_host_t *host) { (void) host; }
