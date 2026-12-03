/* egfx_webview_stub.c --- Unsupported-platform fallback stub  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#include <stdlib.h>

#include "egfx_webview_internal.h"

bool egfx_wv_backend_available (void) { return false; }
const char *egfx_wv_backend_name (void) { return "unsupported"; }

egfx_wv_t *
egfx_wv_create (const egfx_raw_window_handle_t *raw, const char *profile_dir,
                const egfx_wv_callbacks_t *cbs, void *cb_ctx)
{
	(void) raw; (void) profile_dir; (void) cbs; (void) cb_ctx;
	return NULL;
}

void egfx_wv_resize (egfx_wv_t *wv, int phys_w, int phys_h, double scale)
{
	(void) wv; (void) phys_w; (void) phys_h; (void) scale;
}

void egfx_wv_destroy (egfx_wv_t *wv) { (void) wv; }
bool egfx_wv_load_url (egfx_wv_t *wv, const char *url) { (void) wv; (void) url; return false; }
bool egfx_wv_load_html (egfx_wv_t *wv, const char *html, const char *base_url) { (void) wv; (void) html; (void) base_url; return false; }
bool egfx_wv_go_back (egfx_wv_t *wv) { (void) wv; return false; }
bool egfx_wv_go_forward (egfx_wv_t *wv) { (void) wv; return false; }
bool egfx_wv_reload (egfx_wv_t *wv) { (void) wv; return false; }
bool egfx_wv_stop (egfx_wv_t *wv) { (void) wv; return false; }
bool egfx_wv_set_zoom (egfx_wv_t *wv, double zoom) { (void) wv; (void) zoom; return false; }
double egfx_wv_get_zoom (egfx_wv_t *wv) { (void) wv; return 1.0; }
bool egfx_wv_eval_js (egfx_wv_t *wv, int64_t req_id, const char *script) { (void) wv; (void) req_id; (void) script; return false; }
bool egfx_wv_find (egfx_wv_t *wv, const char *query, bool backward, bool case_sensitive) { (void) wv; (void) query; (void) backward; (void) case_sensitive; return false; }
bool egfx_wv_find_clear (egfx_wv_t *wv) { (void) wv; return false; }
bool egfx_wv_focus (egfx_wv_t *wv, bool focus_web) { (void) wv; (void) focus_web; return false; }
bool egfx_wv_is_focused (egfx_wv_t *wv) { (void) wv; return false; }
char *egfx_wv_copy_url (egfx_wv_t *wv) { (void) wv; return NULL; }
char *egfx_wv_copy_title (egfx_wv_t *wv) { (void) wv; return NULL; }
bool egfx_wv_is_loading (egfx_wv_t *wv) { (void) wv; return false; }
bool egfx_wv_can_go_back (egfx_wv_t *wv) { (void) wv; return false; }
bool egfx_wv_can_go_forward (egfx_wv_t *wv) { (void) wv; return false; }
