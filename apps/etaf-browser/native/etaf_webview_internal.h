/* etaf_webview_internal.h --- Platform-neutral native WebView contract  -*- c-file-style: "linux" -*-

   Each desktop OS implements this thin contract on top of its built-in
   multi-process system browser engine, mounted directly inside the child
   container view supplied by `egfx' (`EGFX_GPU_NONE' / `native-container'):
     - macOS:   WKWebView (`WebKit.framework`)
     - Linux:   WebKitGTK (`libwebkit2gtk-4.1.so.0` loaded via `dlopen')
     - Windows: Edge WebView2 (pure C COM + runtime loader / Registry discovery)

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#ifndef ETAF_WEBVIEW_INTERNAL_H
#define ETAF_WEBVIEW_INTERNAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "egfx_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct etaf_wv etaf_wv_t;

typedef struct {
	void (*on_nav_changed)(void *ctx, const char *url, bool loading,
	                       double progress, bool can_back, bool can_fwd);
	void (*on_title_changed)(void *ctx, const char *title);
	void (*on_new_window)(void *ctx, const char *url);
	void (*on_focus_changed)(void *ctx, bool focused);
	void (*on_js_result)(void *ctx, int64_t req_id, bool ok, const char *result);
	void (*on_find_result)(void *ctx, bool found, int count);
} etaf_wv_callbacks_t;

bool        etaf_wv_backend_available (void);
const char *etaf_wv_backend_name (void);

etaf_wv_t  *etaf_wv_create (const egfx_raw_window_handle_t *raw,
                            const char *profile_dir,
                            const etaf_wv_callbacks_t *cbs,
                            void *cb_ctx);
void        etaf_wv_resize (etaf_wv_t *wv, int phys_w, int phys_h, double scale);
void        etaf_wv_destroy (etaf_wv_t *wv);

bool        etaf_wv_load_url (etaf_wv_t *wv, const char *url);
bool        etaf_wv_load_html (etaf_wv_t *wv, const char *html, const char *base_url);
bool        etaf_wv_go_back (etaf_wv_t *wv);
bool        etaf_wv_go_forward (etaf_wv_t *wv);
bool        etaf_wv_reload (etaf_wv_t *wv);
bool        etaf_wv_stop (etaf_wv_t *wv);

bool        etaf_wv_set_zoom (etaf_wv_t *wv, double zoom);
double      etaf_wv_get_zoom (etaf_wv_t *wv);

bool        etaf_wv_eval_js (etaf_wv_t *wv, int64_t req_id, const char *script);
bool        etaf_wv_find (etaf_wv_t *wv, const char *query,
                          bool backward, bool case_sensitive);
bool        etaf_wv_find_clear (etaf_wv_t *wv);

bool        etaf_wv_focus (etaf_wv_t *wv, bool focus_web);
bool        etaf_wv_is_focused (etaf_wv_t *wv);

char       *etaf_wv_copy_url (etaf_wv_t *wv);
char       *etaf_wv_copy_title (etaf_wv_t *wv);
bool        etaf_wv_is_loading (etaf_wv_t *wv);
bool        etaf_wv_can_go_back (etaf_wv_t *wv);
bool        etaf_wv_can_go_forward (etaf_wv_t *wv);

#ifdef __cplusplus
}
#endif

#endif /* ETAF_WEBVIEW_INTERNAL_H */
