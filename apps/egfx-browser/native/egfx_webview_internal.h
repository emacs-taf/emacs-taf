/* egfx_webview_internal.h --- Platform-neutral native WebView contract  -*- c-file-style: "linux" -*-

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

#ifndef EGFX_WEBVIEW_INTERNAL_H
#define EGFX_WEBVIEW_INTERNAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "egfx_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct egfx_wv egfx_wv_t;

typedef struct {
	void (*on_nav_changed)(void *ctx, const char *url, bool loading,
	                       double progress, bool can_back, bool can_fwd);
	void (*on_title_changed)(void *ctx, const char *title);
	void (*on_new_window)(void *ctx, const char *url);
	void (*on_focus_changed)(void *ctx, bool focused);
	void (*on_js_result)(void *ctx, int64_t req_id, bool ok, const char *result);
	void (*on_find_result)(void *ctx, bool found, int count);
} egfx_wv_callbacks_t;

bool        egfx_wv_backend_available (void);
const char *egfx_wv_backend_name (void);

egfx_wv_t  *egfx_wv_create (const egfx_raw_window_handle_t *raw,
                            const char *profile_dir,
                            const egfx_wv_callbacks_t *cbs,
                            void *cb_ctx);
void        egfx_wv_resize (egfx_wv_t *wv, int phys_w, int phys_h, double scale);
void        egfx_wv_destroy (egfx_wv_t *wv);

bool        egfx_wv_load_url (egfx_wv_t *wv, const char *url);
bool        egfx_wv_load_html (egfx_wv_t *wv, const char *html, const char *base_url);
bool        egfx_wv_go_back (egfx_wv_t *wv);
bool        egfx_wv_go_forward (egfx_wv_t *wv);
bool        egfx_wv_reload (egfx_wv_t *wv);
bool        egfx_wv_stop (egfx_wv_t *wv);

bool        egfx_wv_set_zoom (egfx_wv_t *wv, double zoom);
double      egfx_wv_get_zoom (egfx_wv_t *wv);

bool        egfx_wv_eval_js (egfx_wv_t *wv, int64_t req_id, const char *script);
bool        egfx_wv_find (egfx_wv_t *wv, const char *query,
                          bool backward, bool case_sensitive);
bool        egfx_wv_find_clear (egfx_wv_t *wv);

bool        egfx_wv_focus (egfx_wv_t *wv, bool focus_web);
bool        egfx_wv_is_focused (egfx_wv_t *wv);

char       *egfx_wv_copy_url (egfx_wv_t *wv);
char       *egfx_wv_copy_title (egfx_wv_t *wv);
bool        egfx_wv_is_loading (egfx_wv_t *wv);
bool        egfx_wv_can_go_back (egfx_wv_t *wv);
bool        egfx_wv_can_go_forward (egfx_wv_t *wv);

#ifdef __cplusplus
}
#endif

#endif /* EGFX_WEBVIEW_INTERNAL_H */
