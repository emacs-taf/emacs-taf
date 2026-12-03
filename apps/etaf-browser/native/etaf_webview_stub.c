/* etaf_webview_stub.c --- Unsupported-platform fallback stub  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#include <stdlib.h>

#include "etaf_webview_internal.h"

bool etaf_wv_backend_available (void) { return false; }
const char *etaf_wv_backend_name (void) { return "unsupported"; }

etaf_wv_t *
etaf_wv_create (const egfx_raw_window_handle_t *raw, const char *profile_dir,
                const etaf_wv_callbacks_t *cbs, void *cb_ctx)
{
	(void) raw; (void) profile_dir; (void) cbs; (void) cb_ctx;
	return NULL;
}

void etaf_wv_resize (etaf_wv_t *wv, int phys_w, int phys_h, double scale)
{
	(void) wv; (void) phys_w; (void) phys_h; (void) scale;
}

void etaf_wv_destroy (etaf_wv_t *wv) { (void) wv; }
bool etaf_wv_load_url (etaf_wv_t *wv, const char *url) { (void) wv; (void) url; return false; }
bool etaf_wv_load_html (etaf_wv_t *wv, const char *html, const char *base_url) { (void) wv; (void) html; (void) base_url; return false; }
bool etaf_wv_go_back (etaf_wv_t *wv) { (void) wv; return false; }
bool etaf_wv_go_forward (etaf_wv_t *wv) { (void) wv; return false; }
bool etaf_wv_reload (etaf_wv_t *wv) { (void) wv; return false; }
bool etaf_wv_stop (etaf_wv_t *wv) { (void) wv; return false; }
bool etaf_wv_set_zoom (etaf_wv_t *wv, double zoom) { (void) wv; (void) zoom; return false; }
double etaf_wv_get_zoom (etaf_wv_t *wv) { (void) wv; return 1.0; }
bool etaf_wv_eval_js (etaf_wv_t *wv, int64_t req_id, const char *script) { (void) wv; (void) req_id; (void) script; return false; }
bool etaf_wv_find (etaf_wv_t *wv, const char *query, bool backward, bool case_sensitive) { (void) wv; (void) query; (void) backward; (void) case_sensitive; return false; }
bool etaf_wv_find_clear (etaf_wv_t *wv) { (void) wv; return false; }
bool etaf_wv_focus (etaf_wv_t *wv, bool focus_web) { (void) wv; (void) focus_web; return false; }
bool etaf_wv_is_focused (etaf_wv_t *wv) { (void) wv; return false; }
char *etaf_wv_copy_url (etaf_wv_t *wv) { (void) wv; return NULL; }
char *etaf_wv_copy_title (etaf_wv_t *wv) { (void) wv; return NULL; }
bool etaf_wv_is_loading (etaf_wv_t *wv) { (void) wv; return false; }
bool etaf_wv_can_go_back (etaf_wv_t *wv) { (void) wv; return false; }
bool etaf_wv_can_go_forward (etaf_wv_t *wv) { (void) wv; return false; }
