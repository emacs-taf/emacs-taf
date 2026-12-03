/* egfx_webview_linux.c --- Native Linux WebKitGTK backend (zero -dev headers)  -*- c-file-style: "linux" -*-

   Loads `libwebkit2gtk-4.1.so.0' (fallback `libwebkit2gtk-4.0.so.37'),
   `libgtk-3.so.0', `libgobject-2.0.so.0', and `libglib-2.0.so.0' via runtime
   `dlopen', packing a `WebKitWebView' inside `egfx''s pure native `GtkBox'
   container (`EGFX_PLATFORM_GTK').  Works identically on PGTK Wayland,
   PGTK X11, and X11-GTK3 Emacs builds with zero GPU/Vulkan requirement.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#ifndef _GNU_SOURCE
#  define _GNU_SOURCE
#endif

#include <dlfcn.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "egfx_webview_internal.h"

/* -------------------------------------------------------------------------
   Minimal GDK / GLib / WebKitGTK ABI definitions (zero -dev headers)
   ------------------------------------------------------------------------- */

enum {
	EGFX_G_SIGNAL_MATCH_DATA = 1 << 4,
	EGFX_GDK_CONTROL_MASK    = 1 << 2,
	EGFX_GDK_MOD1_MASK       = 1 << 3,
	EGFX_GDK_KEY_ESCAPE      = 0xff1b,
	EGFX_WK_COOKIE_SQLITE    = 1,
	EGFX_WK_FIND_CASE_INSENS = 1 << 0,
	EGFX_WK_FIND_BACKWARDS   = 1 << 3,
	EGFX_WK_FIND_WRAP        = 1 << 4
};

typedef struct {
	int      type;
	void    *window;
	int8_t   send_event;
	uint32_t time;
	uint32_t state;
	uint32_t keyval;
	int      length;
	char    *string;
	uint16_t hardware_keycode;
	uint8_t  group;
	uint32_t is_modifier : 1;
} egfx_gdk_event_key_t;

typedef struct {
	uint32_t domain;
	int      code;
	char    *message;
} egfx_gerror_t;

typedef void (*egfx_g_async_ready_cb)(void *source_object, void *res, void *user_data);

typedef struct {
	bool loaded;
	bool ok;
	void *lib_wk;
	void *lib_jsc;
	void *lib_gtk;
	void *lib_gobj;
	void *lib_glib;

	/* GLib / GObject */
	void          (*g_free)(void *mem);
	void          (*g_object_unref)(void *obj);
	void          (*g_error_free)(egfx_gerror_t *err);
	int           (*g_mkdir_with_parents)(const char *path, int mode);
	unsigned long (*g_signal_connect_data)(void *instance, const char *detailed_signal,
	                                       void *c_handler, void *data,
	                                       void *destroy_data, int connect_flags);
	unsigned int  (*g_signal_handlers_disconnect_matched)(void *instance, int mask,
	                                                      unsigned int signal_id,
	                                                      uint32_t detail,
	                                                      void *closure, void *func,
	                                                      void *data);

	/* GTK3 */
	void (*gtk_box_pack_start)(void *box, void *child, int expand, int fill, unsigned int padding);
	void (*gtk_widget_show)(void *widget);
	void (*gtk_widget_destroy)(void *widget);
	void (*gtk_widget_set_can_focus)(void *widget, int can_focus);
	void (*gtk_widget_grab_focus)(void *widget);
	int  (*gtk_widget_has_focus)(void *widget);
	void *(*gtk_widget_get_parent)(void *widget);
	void *(*gtk_widget_get_toplevel)(void *widget);
	void (*gtk_window_set_focus)(void *window, void *focus);

	/* WebKit2GTK */
	void       *(*wk_data_mgr_new)(const char *first_prop, ...);
	void       *(*wk_ctx_new_with_mgr)(void *mgr);
	void       *(*wk_ctx_get_cookie_mgr)(void *ctx);
	void        (*wk_cookie_set_storage)(void *cm, const char *filename, int storage);
	void       *(*wk_view_new_with_ctx)(void *ctx);
	void       *(*wk_view_new)(void);
	void        (*wk_load_uri)(void *wv, const char *uri);
	void        (*wk_load_html)(void *wv, const char *content, const char *base_uri);
	void        (*wk_go_back)(void *wv);
	void        (*wk_go_forward)(void *wv);
	void        (*wk_reload)(void *wv);
	void        (*wk_stop_loading)(void *wv);
	int         (*wk_can_go_back)(void *wv);
	int         (*wk_can_go_forward)(void *wv);
	int         (*wk_is_loading)(void *wv);
	const char *(*wk_get_uri)(void *wv);
	const char *(*wk_get_title)(void *wv);
	double      (*wk_get_progress)(void *wv);
	void        (*wk_set_zoom)(void *wv, double zoom);
	double      (*wk_get_zoom)(void *wv);
	void       *(*wk_get_find_ctrl)(void *wv);
	void        (*wk_find_search)(void *fc, const char *text, uint32_t opts, unsigned int max_cnt);
	void        (*wk_find_next)(void *fc);
	void        (*wk_find_prev)(void *fc);
	void        (*wk_find_finish)(void *fc);
	void       *(*wk_nav_get_request)(void *nav_action);
	const char *(*wk_req_get_uri)(void *req);

	/* JS eval: modern (WebKitGTK 2.40+) + legacy fallback */
	void  (*wk_eval_js)(void *wv, const char *script, ptrdiff_t len,
	                    const char *world, const char *src_uri,
	                    void *cancellable, egfx_g_async_ready_cb cb, void *user_data);
	void *(*wk_eval_js_finish)(void *wv, void *res, egfx_gerror_t **err);
	void  (*wk_run_js)(void *wv, const char *script, void *cancellable,
	                   egfx_g_async_ready_cb cb, void *user_data);
	void *(*wk_run_js_finish)(void *wv, void *res, egfx_gerror_t **err);
	void *(*wk_js_res_get_val)(void *js_res);
	void  (*wk_js_res_unref)(void *js_res);
	char *(*jsc_value_to_string)(void *val);
} egfx_wk_api_t;

static egfx_wk_api_t g_wk;
static void *g_shared_ctx = NULL;
static char  g_shared_profile[1024];

static void *
wk_sym (void *lib1, void *lib2, const char *name)
{
	void *p = lib1 ? dlsym(lib1, name) : NULL;
	if (!p && lib2)
		p = dlsym(lib2, name);
	if (!p)
		p = dlsym(RTLD_DEFAULT, name);
	return p;
}

static bool
wk_ensure_loaded (void)
{
	if (g_wk.loaded)
		return g_wk.ok;
	g_wk.loaded = true;

	g_wk.lib_wk = dlopen("libwebkit2gtk-4.1.so.0", RTLD_LAZY | RTLD_LOCAL);
	bool is_41 = (g_wk.lib_wk != NULL);
	if (!g_wk.lib_wk)
		g_wk.lib_wk = dlopen("libwebkit2gtk-4.0.so.37", RTLD_LAZY | RTLD_LOCAL);
	if (!g_wk.lib_wk)
		return false;

	g_wk.lib_jsc = dlopen(is_41 ? "libjavascriptcoregtk-4.1.so.0"
	                            : "libjavascriptcoregtk-4.0.so.18",
	                      RTLD_LAZY | RTLD_LOCAL);
	g_wk.lib_gtk  = dlopen("libgtk-3.so.0", RTLD_LAZY | RTLD_LOCAL);
	g_wk.lib_gobj = dlopen("libgobject-2.0.so.0", RTLD_LAZY | RTLD_LOCAL);
	g_wk.lib_glib = dlopen("libglib-2.0.so.0", RTLD_LAZY | RTLD_LOCAL);

#define REQ(field, lib1, lib2, sym)                                    \
	do {                                                           \
		*(void **) (&g_wk.field) = wk_sym(lib1, lib2, sym);    \
		if (!g_wk.field)                                       \
			return false;                                  \
	} while (0)
#define OPT(field, lib1, lib2, sym)                                    \
	(*(void **) (&g_wk.field) = wk_sym(lib1, lib2, sym))

	REQ(g_free, g_wk.lib_glib, NULL, "g_free");
	REQ(g_object_unref, g_wk.lib_gobj, NULL, "g_object_unref");
	REQ(g_error_free, g_wk.lib_glib, NULL, "g_error_free");
	OPT(g_mkdir_with_parents, g_wk.lib_glib, NULL, "g_mkdir_with_parents");
	REQ(g_signal_connect_data, g_wk.lib_gobj, NULL, "g_signal_connect_data");
	REQ(g_signal_handlers_disconnect_matched, g_wk.lib_gobj, NULL,
	    "g_signal_handlers_disconnect_matched");

	REQ(gtk_box_pack_start, g_wk.lib_gtk, NULL, "gtk_box_pack_start");
	REQ(gtk_widget_show, g_wk.lib_gtk, NULL, "gtk_widget_show");
	REQ(gtk_widget_destroy, g_wk.lib_gtk, NULL, "gtk_widget_destroy");
	REQ(gtk_widget_set_can_focus, g_wk.lib_gtk, NULL, "gtk_widget_set_can_focus");
	REQ(gtk_widget_grab_focus, g_wk.lib_gtk, NULL, "gtk_widget_grab_focus");
	REQ(gtk_widget_has_focus, g_wk.lib_gtk, NULL, "gtk_widget_has_focus");
	REQ(gtk_widget_get_parent, g_wk.lib_gtk, NULL, "gtk_widget_get_parent");
	OPT(gtk_widget_get_toplevel, g_wk.lib_gtk, NULL, "gtk_widget_get_toplevel");
	OPT(gtk_window_set_focus, g_wk.lib_gtk, NULL, "gtk_window_set_focus");

	OPT(wk_data_mgr_new, g_wk.lib_wk, NULL, "webkit_website_data_manager_new");
	OPT(wk_ctx_new_with_mgr, g_wk.lib_wk, NULL, "webkit_web_context_new_with_website_data_manager");
	OPT(wk_ctx_get_cookie_mgr, g_wk.lib_wk, NULL, "webkit_web_context_get_cookie_manager");
	OPT(wk_cookie_set_storage, g_wk.lib_wk, NULL, "webkit_cookie_manager_set_persistent_storage");
	OPT(wk_view_new_with_ctx, g_wk.lib_wk, NULL, "webkit_web_view_new_with_context");
	REQ(wk_view_new, g_wk.lib_wk, NULL, "webkit_web_view_new");
	REQ(wk_load_uri, g_wk.lib_wk, NULL, "webkit_web_view_load_uri");
	REQ(wk_load_html, g_wk.lib_wk, NULL, "webkit_web_view_load_html");
	REQ(wk_go_back, g_wk.lib_wk, NULL, "webkit_web_view_go_back");
	REQ(wk_go_forward, g_wk.lib_wk, NULL, "webkit_web_view_go_forward");
	REQ(wk_reload, g_wk.lib_wk, NULL, "webkit_web_view_reload");
	REQ(wk_stop_loading, g_wk.lib_wk, NULL, "webkit_web_view_stop_loading");
	REQ(wk_can_go_back, g_wk.lib_wk, NULL, "webkit_web_view_can_go_back");
	REQ(wk_can_go_forward, g_wk.lib_wk, NULL, "webkit_web_view_can_go_forward");
	REQ(wk_is_loading, g_wk.lib_wk, NULL, "webkit_web_view_is_loading");
	REQ(wk_get_uri, g_wk.lib_wk, NULL, "webkit_web_view_get_uri");
	REQ(wk_get_title, g_wk.lib_wk, NULL, "webkit_web_view_get_title");
	REQ(wk_get_progress, g_wk.lib_wk, NULL, "webkit_web_view_get_estimated_load_progress");
	REQ(wk_set_zoom, g_wk.lib_wk, NULL, "webkit_web_view_set_zoom_level");
	REQ(wk_get_zoom, g_wk.lib_wk, NULL, "webkit_web_view_get_zoom_level");
	OPT(wk_get_find_ctrl, g_wk.lib_wk, NULL, "webkit_web_view_get_find_controller");
	OPT(wk_find_search, g_wk.lib_wk, NULL, "webkit_find_controller_search");
	OPT(wk_find_next, g_wk.lib_wk, NULL, "webkit_find_controller_search_next");
	OPT(wk_find_prev, g_wk.lib_wk, NULL, "webkit_find_controller_search_previous");
	OPT(wk_find_finish, g_wk.lib_wk, NULL, "webkit_find_controller_search_finish");
	OPT(wk_nav_get_request, g_wk.lib_wk, NULL, "webkit_navigation_action_get_request");
	OPT(wk_req_get_uri, g_wk.lib_wk, NULL, "webkit_uri_request_get_uri");

	OPT(wk_eval_js, g_wk.lib_wk, NULL, "webkit_web_view_evaluate_javascript");
	OPT(wk_eval_js_finish, g_wk.lib_wk, NULL, "webkit_web_view_evaluate_javascript_finish");
	OPT(wk_run_js, g_wk.lib_wk, NULL, "webkit_web_view_run_javascript");
	OPT(wk_run_js_finish, g_wk.lib_wk, NULL, "webkit_web_view_run_javascript_finish");
	OPT(wk_js_res_get_val, g_wk.lib_wk, NULL, "webkit_javascript_result_get_js_value");
	OPT(wk_js_res_unref, g_wk.lib_wk, NULL, "webkit_javascript_result_unref");
	OPT(jsc_value_to_string, g_wk.lib_wk, g_wk.lib_jsc, "jsc_value_to_string");

#undef REQ
#undef OPT

	g_wk.ok = true;
	return true;
}

static char *
egfx_strdup_safe (const char *s)
{
	if (!s) s = "";
	size_t n = strlen(s);
	char *out = malloc(n + 1);
	if (out)
		memcpy(out, s, n + 1);
	return out;
}

struct egfx_wv {
	egfx_wv_callbacks_t cbs;
	void               *cb_ctx;
	void               *gtk_box;
	void               *webview;
	void               *find_ctrl;
	char               *last_find;
	bool                allow_web_focus;
	bool                restoring_focus;
	bool                last_focused;
	bool                destroyed;
};

typedef struct {
	egfx_wv_t *wv;
	int64_t    req_id;
} egfx_js_req_t;

static void
lx_restore_emacs_focus (egfx_wv_t *wv)
{
	if (!wv || !wv->gtk_box)
		return;
	void *par = g_wk.gtk_widget_get_parent(wv->gtk_box);
	if (par) {
		g_wk.gtk_widget_grab_focus(par);
		return;
	}
	if (g_wk.gtk_widget_get_toplevel && g_wk.gtk_window_set_focus) {
		void *top = g_wk.gtk_widget_get_toplevel(wv->gtk_box);
		if (top)
			g_wk.gtk_window_set_focus(top, NULL);
	}
}

static void
lx_emit_nav (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview || !wv->cbs.on_nav_changed)
		return;
	const char *uri = g_wk.wk_get_uri(wv->webview);
	wv->cbs.on_nav_changed(
		wv->cb_ctx,
		uri ? uri : "",
		g_wk.wk_is_loading(wv->webview) != 0,
		g_wk.wk_get_progress(wv->webview),
		g_wk.wk_can_go_back(wv->webview) != 0,
		g_wk.wk_can_go_forward(wv->webview) != 0);
}

static void
sig_notify_title (void *obj, void *pspec, void *data)
{
	(void) obj; (void) pspec;
	egfx_wv_t *wv = (egfx_wv_t *) data;
	if (!wv || wv->destroyed || !wv->webview || !wv->cbs.on_title_changed)
		return;
	const char *title = g_wk.wk_get_title(wv->webview);
	wv->cbs.on_title_changed(wv->cb_ctx, title ? title : "");
}

static void
sig_notify_nav (void *obj, void *pspec, void *data)
{
	(void) obj; (void) pspec;
	lx_emit_nav((egfx_wv_t *) data);
}

static void *
sig_create_new_window (void *obj, void *nav_action, void *data)
{
	(void) obj;
	egfx_wv_t *wv = (egfx_wv_t *) data;
	if (wv && !wv->destroyed && wv->cbs.on_new_window
	    && g_wk.wk_nav_get_request && g_wk.wk_req_get_uri) {
		void *req = g_wk.wk_nav_get_request(nav_action);
		const char *uri = req ? g_wk.wk_req_get_uri(req) : NULL;
		if (uri && uri[0])
			wv->cbs.on_new_window(wv->cb_ctx, uri);
	}
	return NULL;
}

static int
sig_button_press (void *widget, void *ev, void *data)
{
	(void) widget; (void) ev;
	egfx_wv_t *wv = (egfx_wv_t *) data;
	if (wv && !wv->destroyed)
		wv->allow_web_focus = true;
	return 0;
}

static int
sig_focus_in (void *widget, void *ev, void *data)
{
	(void) widget; (void) ev;
	egfx_wv_t *wv = (egfx_wv_t *) data;
	if (!wv || wv->destroyed)
		return 0;
	/* Reject programmatic focus hijacks (<input autofocus> / JS el.focus())
	   while Emacs owns keyboard mode (`allow_web_focus == false'). */
	if (!wv->allow_web_focus) {
		if (!wv->restoring_focus) {
			wv->restoring_focus = true;
			lx_restore_emacs_focus(wv);
			wv->restoring_focus = false;
		}
		return 0;
	}
	if (!wv->last_focused) {
		wv->last_focused = true;
		if (wv->cbs.on_focus_changed)
			wv->cbs.on_focus_changed(wv->cb_ctx, true);
	}
	return 0;
}

static int
sig_focus_out (void *widget, void *ev, void *data)
{
	(void) widget; (void) ev;
	egfx_wv_t *wv = (egfx_wv_t *) data;
	if (!wv || wv->destroyed)
		return 0;
	wv->allow_web_focus = false;
	if (wv->last_focused) {
		wv->last_focused = false;
		if (wv->cbs.on_focus_changed)
			wv->cbs.on_focus_changed(wv->cb_ctx, false);
	}
	return 0;
}

static int
sig_key_press (void *widget, void *raw_ev, void *data)
{
	(void) widget;
	egfx_wv_t *wv = (egfx_wv_t *) data;
	egfx_gdk_event_key_t *ev = (egfx_gdk_event_key_t *) raw_ev;
	if (!wv || wv->destroyed || !ev)
		return 0;
	uint32_t mods = ev->state & (EGFX_GDK_CONTROL_MASK | EGFX_GDK_MOD1_MASK);
	if (ev->keyval == EGFX_GDK_KEY_ESCAPE && mods == 0) {
		wv->allow_web_focus = false;
		lx_restore_emacs_focus(wv);
		return 1;
	}
	if ((mods == EGFX_GDK_CONTROL_MASK) && (ev->keyval == 'g' || ev->keyval == 'G')) {
		wv->allow_web_focus = false;
		lx_restore_emacs_focus(wv);
		return 1;
	}
	return 0;
}

static void
sig_found_text (void *fc, unsigned int match_count, void *data)
{
	(void) fc;
	egfx_wv_t *wv = (egfx_wv_t *) data;
	if (wv && !wv->destroyed && wv->cbs.on_find_result)
		wv->cbs.on_find_result(wv->cb_ctx, true, (int) match_count);
}

static void
sig_failed_find (void *fc, void *data)
{
	(void) fc;
	egfx_wv_t *wv = (egfx_wv_t *) data;
	if (wv && !wv->destroyed && wv->cbs.on_find_result)
		wv->cbs.on_find_result(wv->cb_ctx, false, 0);
}

static void *
lx_get_or_create_context (const char *profile_dir)
{
	if (!profile_dir || !profile_dir[0]
	    || !g_wk.wk_data_mgr_new || !g_wk.wk_ctx_new_with_mgr)
		return NULL;
	if (g_shared_ctx && strcmp(g_shared_profile, profile_dir) == 0)
		return g_shared_ctx;

	char data_dir[1100], cache_dir[1100], cookie_path[1100];
	snprintf(data_dir, sizeof data_dir, "%s/data", profile_dir);
	snprintf(cache_dir, sizeof cache_dir, "%s/cache", profile_dir);
	snprintf(cookie_path, sizeof cookie_path, "%s/cookies.sqlite", profile_dir);
	if (g_wk.g_mkdir_with_parents) {
		g_wk.g_mkdir_with_parents(data_dir, 0700);
		g_wk.g_mkdir_with_parents(cache_dir, 0700);
	}
	void *mgr = g_wk.wk_data_mgr_new(
		"base-data-directory", data_dir,
		"base-cache-directory", cache_dir,
		(char *) NULL);
	if (!mgr)
		return NULL;
	void *ctx = g_wk.wk_ctx_new_with_mgr(mgr);
	g_wk.g_object_unref(mgr);
	if (!ctx)
		return NULL;
	if (g_wk.wk_ctx_get_cookie_mgr && g_wk.wk_cookie_set_storage) {
		void *cm = g_wk.wk_ctx_get_cookie_mgr(ctx);
		if (cm)
			g_wk.wk_cookie_set_storage(cm, cookie_path, EGFX_WK_COOKIE_SQLITE);
	}
	g_shared_ctx = ctx;
	snprintf(g_shared_profile, sizeof g_shared_profile, "%s", profile_dir);
	return ctx;
}

bool
egfx_wv_backend_available (void)
{
	return wk_ensure_loaded();
}

const char *
egfx_wv_backend_name (void)
{
	return wk_ensure_loaded() ? "webkitgtk" : "unsupported";
}

egfx_wv_t *
egfx_wv_create (const egfx_raw_window_handle_t *raw,
                const char *profile_dir,
                const egfx_wv_callbacks_t *cbs,
                void *cb_ctx)
{
	if (!raw || raw->platform != EGFX_PLATFORM_GTK || !raw->handle.gtk.gtk_widget)
		return NULL;
	if (!wk_ensure_loaded())
		return NULL;

	egfx_wv_t *wv = calloc(1, sizeof *wv);
	if (!wv)
		return NULL;
	if (cbs)
		wv->cbs = *cbs;
	wv->cb_ctx = cb_ctx;
	wv->gtk_box = raw->handle.gtk.gtk_widget;

	void *ctx = lx_get_or_create_context(profile_dir);
	wv->webview = (ctx && g_wk.wk_view_new_with_ctx)
		? g_wk.wk_view_new_with_ctx(ctx)
		: g_wk.wk_view_new();
	if (!wv->webview) {
		free(wv);
		return NULL;
	}

	g_wk.gtk_widget_set_can_focus(wv->webview, 1);
	g_wk.gtk_box_pack_start(wv->gtk_box, wv->webview, 1, 1, 0);
	g_wk.gtk_widget_show(wv->webview);

	g_wk.g_signal_connect_data(wv->webview, "notify::title",
	                           (void *) sig_notify_title, wv, NULL, 0);
	g_wk.g_signal_connect_data(wv->webview, "notify::uri",
	                           (void *) sig_notify_nav, wv, NULL, 0);
	g_wk.g_signal_connect_data(wv->webview, "notify::is-loading",
	                           (void *) sig_notify_nav, wv, NULL, 0);
	g_wk.g_signal_connect_data(wv->webview, "notify::estimated-load-progress",
	                           (void *) sig_notify_nav, wv, NULL, 0);
	g_wk.g_signal_connect_data(wv->webview, "create",
	                           (void *) sig_create_new_window, wv, NULL, 0);
	g_wk.g_signal_connect_data(wv->webview, "button-press-event",
	                           (void *) sig_button_press, wv, NULL, 0);
	g_wk.g_signal_connect_data(wv->webview, "focus-in-event",
	                           (void *) sig_focus_in, wv, NULL, 0);
	g_wk.g_signal_connect_data(wv->webview, "focus-out-event",
	                           (void *) sig_focus_out, wv, NULL, 0);
	g_wk.g_signal_connect_data(wv->webview, "key-press-event",
	                           (void *) sig_key_press, wv, NULL, 0);

	if (g_wk.wk_get_find_ctrl) {
		wv->find_ctrl = g_wk.wk_get_find_ctrl(wv->webview);
		if (wv->find_ctrl) {
			g_wk.g_signal_connect_data(wv->find_ctrl, "found-text",
			                           (void *) sig_found_text, wv, NULL, 0);
			g_wk.g_signal_connect_data(wv->find_ctrl, "failed-to-find-text",
			                           (void *) sig_failed_find, wv, NULL, 0);
		}
	}
	return wv;
}

void
egfx_wv_resize (egfx_wv_t *wv, int phys_w, int phys_h, double scale)
{
	(void) wv; (void) phys_w; (void) phys_h; (void) scale;
	/* GtkBox automatically allocates full size to its expanded WebKitWebView child. */
}

void
egfx_wv_destroy (egfx_wv_t *wv)
{
	if (!wv)
		return;
	wv->destroyed = true;
	if (wv->find_ctrl) {
		g_wk.g_signal_handlers_disconnect_matched(
			wv->find_ctrl, EGFX_G_SIGNAL_MATCH_DATA, 0, 0, NULL, NULL, wv);
		wv->find_ctrl = NULL;
	}
	if (wv->webview) {
		if (g_wk.gtk_widget_has_focus(wv->webview))
			lx_restore_emacs_focus(wv);
		g_wk.g_signal_handlers_disconnect_matched(
			wv->webview, EGFX_G_SIGNAL_MATCH_DATA, 0, 0, NULL, NULL, wv);
		g_wk.wk_stop_loading(wv->webview);
		g_wk.gtk_widget_destroy(wv->webview);
		wv->webview = NULL;
	}
	free(wv->last_find);
	free(wv);
}

bool
egfx_wv_load_url (egfx_wv_t *wv, const char *url)
{
	if (!wv || wv->destroyed || !wv->webview || !url || !url[0])
		return false;
	g_wk.wk_load_uri(wv->webview, url);
	return true;
}

bool
egfx_wv_load_html (egfx_wv_t *wv, const char *html, const char *base_url)
{
	if (!wv || wv->destroyed || !wv->webview || !html)
		return false;
	g_wk.wk_load_html(wv->webview, html, base_url);
	return true;
}

bool egfx_wv_go_back (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview || !g_wk.wk_can_go_back(wv->webview))
		return false;
	g_wk.wk_go_back(wv->webview);
	return true;
}

bool egfx_wv_go_forward (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview || !g_wk.wk_can_go_forward(wv->webview))
		return false;
	g_wk.wk_go_forward(wv->webview);
	return true;
}

bool egfx_wv_reload (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	g_wk.wk_reload(wv->webview);
	return true;
}

bool egfx_wv_stop (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	g_wk.wk_stop_loading(wv->webview);
	return true;
}

bool egfx_wv_set_zoom (egfx_wv_t *wv, double zoom)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	if (zoom < 0.25) zoom = 0.25;
	if (zoom > 5.0)  zoom = 5.0;
	g_wk.wk_set_zoom(wv->webview, zoom);
	return true;
}

double egfx_wv_get_zoom (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return 1.0;
	return g_wk.wk_get_zoom(wv->webview);
}

static void
on_eval_js_done (void *source, void *res, void *user_data)
{
	egfx_js_req_t *req = (egfx_js_req_t *) user_data;
	if (!req)
		return;
	egfx_wv_t *wv = req->wv;
	int64_t req_id = req->req_id;
	free(req);

	egfx_gerror_t *err = NULL;
	void *jsc_val = g_wk.wk_eval_js_finish(source, res, &err);
	if (err) {
		if (wv && !wv->destroyed && wv->cbs.on_js_result)
			wv->cbs.on_js_result(wv->cb_ctx, req_id, false,
			                     err->message ? err->message : "JavaScript error");
		g_wk.g_error_free(err);
		return;
	}
	char *str = (jsc_val && g_wk.jsc_value_to_string)
		? g_wk.jsc_value_to_string(jsc_val) : NULL;
	if (wv && !wv->destroyed && wv->cbs.on_js_result)
		wv->cbs.on_js_result(wv->cb_ctx, req_id, true, str ? str : "");
	if (str)
		g_wk.g_free(str);
	if (jsc_val)
		g_wk.g_object_unref(jsc_val);
}

static void
on_run_js_done (void *source, void *res, void *user_data)
{
	egfx_js_req_t *req = (egfx_js_req_t *) user_data;
	if (!req)
		return;
	egfx_wv_t *wv = req->wv;
	int64_t req_id = req->req_id;
	free(req);

	egfx_gerror_t *err = NULL;
	void *js_res = g_wk.wk_run_js_finish(source, res, &err);
	if (err) {
		if (wv && !wv->destroyed && wv->cbs.on_js_result)
			wv->cbs.on_js_result(wv->cb_ctx, req_id, false,
			                     err->message ? err->message : "JavaScript error");
		g_wk.g_error_free(err);
		return;
	}
	char *str = NULL;
	if (js_res && g_wk.wk_js_res_get_val && g_wk.jsc_value_to_string) {
		void *val = g_wk.wk_js_res_get_val(js_res);
		if (val)
			str = g_wk.jsc_value_to_string(val);
	}
	if (wv && !wv->destroyed && wv->cbs.on_js_result)
		wv->cbs.on_js_result(wv->cb_ctx, req_id, true, str ? str : "");
	if (str)
		g_wk.g_free(str);
	if (js_res && g_wk.wk_js_res_unref)
		g_wk.wk_js_res_unref(js_res);
}

bool
egfx_wv_eval_js (egfx_wv_t *wv, int64_t req_id, const char *script)
{
	if (!wv || wv->destroyed || !wv->webview || !script)
		return false;
	egfx_js_req_t *req = calloc(1, sizeof *req);
	if (!req)
		return false;
	req->wv = wv;
	req->req_id = req_id;
	if (g_wk.wk_eval_js && g_wk.wk_eval_js_finish) {
		g_wk.wk_eval_js(wv->webview, script, -1, NULL, NULL, NULL, on_eval_js_done, req);
		return true;
	}
	if (g_wk.wk_run_js && g_wk.wk_run_js_finish) {
		g_wk.wk_run_js(wv->webview, script, NULL, on_run_js_done, req);
		return true;
	}
	free(req);
	return false;
}

bool
egfx_wv_find (egfx_wv_t *wv, const char *query, bool backward, bool case_sensitive)
{
	if (!wv || wv->destroyed || !wv->find_ctrl || !g_wk.wk_find_search)
		return false;
	if (!query || !query[0])
		return egfx_wv_find_clear(wv);
	if (wv->last_find && strcmp(wv->last_find, query) == 0) {
		if (backward && g_wk.wk_find_prev) {
			g_wk.wk_find_prev(wv->find_ctrl);
			return true;
		}
		if (!backward && g_wk.wk_find_next) {
			g_wk.wk_find_next(wv->find_ctrl);
			return true;
		}
	}
	free(wv->last_find);
	wv->last_find = egfx_strdup_safe(query);
	uint32_t opts = EGFX_WK_FIND_WRAP;
	if (!case_sensitive) opts |= EGFX_WK_FIND_CASE_INSENS;
	if (backward)        opts |= EGFX_WK_FIND_BACKWARDS;
	g_wk.wk_find_search(wv->find_ctrl, query, opts, 1000u);
	return true;
}

bool
egfx_wv_find_clear (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->find_ctrl || !g_wk.wk_find_finish)
		return false;
	free(wv->last_find);
	wv->last_find = NULL;
	g_wk.wk_find_finish(wv->find_ctrl);
	return true;
}

bool
egfx_wv_focus (egfx_wv_t *wv, bool focus_web)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	wv->allow_web_focus = focus_web;
	if (focus_web)
		g_wk.gtk_widget_grab_focus(wv->webview);
	else
		lx_restore_emacs_focus(wv);
	return true;
}

bool
egfx_wv_is_focused (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	return g_wk.gtk_widget_has_focus(wv->webview) != 0;
}

char *
egfx_wv_copy_url (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return egfx_strdup_safe("");
	return egfx_strdup_safe(g_wk.wk_get_uri(wv->webview));
}

char *
egfx_wv_copy_title (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return egfx_strdup_safe("");
	return egfx_strdup_safe(g_wk.wk_get_title(wv->webview));
}

bool
egfx_wv_is_loading (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	return g_wk.wk_is_loading(wv->webview) != 0;
}

bool
egfx_wv_can_go_back (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	return g_wk.wk_can_go_back(wv->webview) != 0;
}

bool
egfx_wv_can_go_forward (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	return g_wk.wk_can_go_forward(wv->webview) != 0;
}
