/* etaf_webview_module.c --- Emacs dynamic module & egfx provider for etaf-browser  -*- c-file-style: "linux" -*-

   Registers the GPU-less `"etaf-webview"' native container provider with
   `egfx' (`vtable.render = NULL', `EGFX_GPU_NONE') and routes synchronous
   RPC calls + `<1ms' OS-pipe events between Emacs Lisp and the platform
   WebView backend.

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#include <emacs-module.h>

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "egfx_abi.h"
#include "etaf_webview_internal.h"

int plugin_is_GPL_compatible;

typedef struct {
	egfx_surface_t        *surf;
	const egfx_host_api_t *host;
	etaf_wv_t             *wv;
	atomic_bool            destroyed;
} etaf_wv_prov_t;

/* -------------------------------------------------------------------------
   Helpers for egfx_val_t argument extraction & result building
   ------------------------------------------------------------------------- */

static bool
val_to_cstr (const egfx_val_t *v, const char **out_ptr, char **out_tmp)
{
	*out_ptr = NULL;
	*out_tmp = NULL;
	if (!v)
		return false;
	if (v->kind == EGFX_VAL_STRING || v->kind == EGFX_VAL_SYMBOL) {
		if (!v->as.str.ptr) {
			*out_ptr = "";
			return true;
		}
		if (v->as.str.len == 0 || v->as.str.ptr[v->as.str.len] == '\0') {
			*out_ptr = v->as.str.ptr;
			return true;
		}
		char *copy = malloc(v->as.str.len + 1);
		if (!copy)
			return false;
		memcpy(copy, v->as.str.ptr, v->as.str.len);
		copy[v->as.str.len] = '\0';
		*out_ptr = copy;
		*out_tmp = copy;
		return true;
	}
	if (v->kind == EGFX_VAL_BYTES) {
		if (!v->as.bytes.ptr || v->as.bytes.len == 0) {
			*out_ptr = "";
			return true;
		}
		char *copy = malloc(v->as.bytes.len + 1);
		if (!copy)
			return false;
		memcpy(copy, v->as.bytes.ptr, v->as.bytes.len);
		copy[v->as.bytes.len] = '\0';
		*out_ptr = copy;
		*out_tmp = copy;
		return true;
	}
	return false;
}

static bool
val_to_bool (const egfx_val_t *v)
{
	if (!v)
		return false;
	switch (v->kind) {
	case EGFX_VAL_NIL:    return false;
	case EGFX_VAL_BOOL:   return v->as.b;
	case EGFX_VAL_INT:    return v->as.i != 0;
	case EGFX_VAL_DOUBLE: return v->as.d != 0.0;
	default:              return true;
	}
}

static double
val_to_double (const egfx_val_t *v, double fallback)
{
	if (!v)
		return fallback;
	if (v->kind == EGFX_VAL_DOUBLE)
		return v->as.d;
	if (v->kind == EGFX_VAL_INT)
		return (double) v->as.i;
	return fallback;
}

static int64_t
val_to_int64 (const egfx_val_t *v, int64_t fallback)
{
	if (!v)
		return fallback;
	if (v->kind == EGFX_VAL_INT)
		return v->as.i;
	if (v->kind == EGFX_VAL_DOUBLE)
		return (int64_t) v->as.d;
	return fallback;
}

static egfx_val_t
mk_bool (bool b)
{
	egfx_val_t v;
	memset(&v, 0, sizeof v);
	v.kind = EGFX_VAL_BOOL;
	v.as.b = b;
	return v;
}

static egfx_val_t
mk_int (int64_t i)
{
	egfx_val_t v;
	memset(&v, 0, sizeof v);
	v.kind = EGFX_VAL_INT;
	v.as.i = i;
	return v;
}

static egfx_val_t
mk_double (double d)
{
	egfx_val_t v;
	memset(&v, 0, sizeof v);
	v.kind = EGFX_VAL_DOUBLE;
	v.as.d = d;
	return v;
}

static egfx_val_t
mk_str_ref (const char *s)
{
	egfx_val_t v;
	memset(&v, 0, sizeof v);
	v.kind = EGFX_VAL_STRING;
	v.as.str.ptr = s ? s : "";
	v.as.str.len = s ? strlen(s) : 0;
	return v;
}

static egfx_val_t
mk_str_owned (char *s)
{
	egfx_val_t v;
	memset(&v, 0, sizeof v);
	if (!s) {
		v.kind = EGFX_VAL_STRING;
		v.as.str.ptr = "";
		v.as.str.len = 0;
		return v;
	}
	v.kind = EGFX_VAL_STRING;
	v.owned = true;
	v.as.str.ptr = s;
	v.as.str.len = strlen(s);
	return v;
}

static egfx_val_t
mk_sym_ref (const char *s)
{
	egfx_val_t v;
	memset(&v, 0, sizeof v);
	v.kind = EGFX_VAL_SYMBOL;
	v.as.str.ptr = s ? s : "nil";
	v.as.str.len = s ? strlen(s) : 3;
	return v;
}

/* -------------------------------------------------------------------------
   Platform callbacks -> egfx custom events (<1ms pipe delivery)
   ------------------------------------------------------------------------- */

static void
cb_nav_changed (void *ctx, const char *url, bool loading,
                double progress, bool can_back, bool can_fwd)
{
	etaf_wv_prov_t *p = (etaf_wv_prov_t *) ctx;
	if (!p || !p->host || !p->host->emit_event
	    || atomic_load_explicit(&p->destroyed, memory_order_acquire))
		return;
	egfx_kv_t kvs[5] = {
		{ "url",         mk_str_ref(url) },
		{ "loading",     mk_bool(loading) },
		{ "progress",    mk_double(progress) },
		{ "can-back",    mk_bool(can_back) },
		{ "can-forward", mk_bool(can_fwd) },
	};
	p->host->emit_event(p->surf, "nav-changed", kvs, 5);
}

static void
cb_title_changed (void *ctx, const char *title)
{
	etaf_wv_prov_t *p = (etaf_wv_prov_t *) ctx;
	if (!p || !p->host || !p->host->emit_event
	    || atomic_load_explicit(&p->destroyed, memory_order_acquire))
		return;
	egfx_kv_t kvs[1] = {
		{ "title", mk_str_ref(title) },
	};
	p->host->emit_event(p->surf, "title-changed", kvs, 1);
}

static void
cb_new_window (void *ctx, const char *url)
{
	etaf_wv_prov_t *p = (etaf_wv_prov_t *) ctx;
	if (!p || !p->host || !p->host->emit_event
	    || atomic_load_explicit(&p->destroyed, memory_order_acquire))
		return;
	egfx_kv_t kvs[1] = {
		{ "url", mk_str_ref(url) },
	};
	p->host->emit_event(p->surf, "new-window", kvs, 1);
}

static void
cb_focus_changed (void *ctx, bool focused)
{
	etaf_wv_prov_t *p = (etaf_wv_prov_t *) ctx;
	if (!p || !p->host || !p->host->emit_event
	    || atomic_load_explicit(&p->destroyed, memory_order_acquire))
		return;
	egfx_kv_t kvs[1] = {
		{ "focused", mk_bool(focused) },
	};
	p->host->emit_event(p->surf, "focus-changed", kvs, 1);
}

static void
cb_js_result (void *ctx, int64_t req_id, bool ok, const char *result)
{
	etaf_wv_prov_t *p = (etaf_wv_prov_t *) ctx;
	if (!p || !p->host || !p->host->emit_event
	    || atomic_load_explicit(&p->destroyed, memory_order_acquire))
		return;
	egfx_kv_t kvs[3] = {
		{ "id",    mk_int(req_id) },
		{ "ok",    mk_bool(ok) },
		{ "value", mk_str_ref(result) },
	};
	p->host->emit_event(p->surf, "js-result", kvs, 3);
}

static void
cb_find_result (void *ctx, bool found, int count)
{
	etaf_wv_prov_t *p = (etaf_wv_prov_t *) ctx;
	if (!p || !p->host || !p->host->emit_event
	    || atomic_load_explicit(&p->destroyed, memory_order_acquire))
		return;
	egfx_kv_t kvs[2] = {
		{ "found", mk_bool(found) },
		{ "count", mk_int(count) },
	};
	p->host->emit_event(p->surf, "find-result", kvs, 2);
}

/* -------------------------------------------------------------------------
   egfx Provider VTable (`render = NULL' => pure native container mode)
   ------------------------------------------------------------------------- */

static void *
wv_prov_create (egfx_surface_t *surf, const egfx_host_api_t *host,
                const egfx_gpu_desc_t *gpu, const char *init_args)
{
	(void) gpu;
	if (!surf || !host || !host->get_raw_handle)
		return NULL;
	egfx_raw_window_handle_t raw;
	memset(&raw, 0, sizeof raw);
	if (!host->get_raw_handle(surf, &raw))
		return NULL;

	etaf_wv_prov_t *p = calloc(1, sizeof *p);
	if (!p)
		return NULL;
	p->surf = surf;
	p->host = host;
	atomic_init(&p->destroyed, false);

	etaf_wv_callbacks_t cbs = {
		.on_nav_changed   = cb_nav_changed,
		.on_title_changed = cb_title_changed,
		.on_new_window    = cb_new_window,
		.on_focus_changed = cb_focus_changed,
		.on_js_result     = cb_js_result,
		.on_find_result   = cb_find_result,
	};
	p->wv = etaf_wv_create(&raw, init_args, &cbs, p);
	if (!p->wv) {
		free(p);
		return NULL;
	}
	return p;
}

static void
wv_prov_resize (void *user, int phys_w, int phys_h, double scale)
{
	etaf_wv_prov_t *p = (etaf_wv_prov_t *) user;
	if (!p || !p->wv || atomic_load_explicit(&p->destroyed, memory_order_acquire))
		return;
	etaf_wv_resize(p->wv, phys_w, phys_h, scale);
}

static void
wv_prov_destroy (void *user)
{
	etaf_wv_prov_t *p = (etaf_wv_prov_t *) user;
	if (!p)
		return;
	atomic_store_explicit(&p->destroyed, true, memory_order_release);
	if (p->wv) {
		etaf_wv_destroy(p->wv);
		p->wv = NULL;
	}
	free(p);
}

static bool
wv_prov_call (void *user, const char *method,
              const egfx_val_t *args, size_t nargs,
              egfx_val_t *out_result, char *err_buf, size_t err_cap)
{
	etaf_wv_prov_t *p = (etaf_wv_prov_t *) user;
	if (!p || !p->wv || !method
	    || atomic_load_explicit(&p->destroyed, memory_order_acquire)) {
		snprintf(err_buf, err_cap, "WebView instance is not live");
		return false;
	}

	if (strcmp(method, "load-url") == 0) {
		const char *url = NULL;
		char *tmp = NULL;
		if (nargs < 1 || !val_to_cstr(&args[0], &url, &tmp)) {
			snprintf(err_buf, err_cap, "load-url requires a URL string");
			return false;
		}
		bool ok = etaf_wv_load_url(p->wv, url);
		free(tmp);
		*out_result = mk_bool(ok);
		return true;
	}

	if (strcmp(method, "load-html") == 0) {
		const char *html = NULL;
		const char *base = NULL;
		char *tmp_html = NULL;
		char *tmp_base = NULL;
		if (nargs < 1 || !val_to_cstr(&args[0], &html, &tmp_html)) {
			snprintf(err_buf, err_cap, "load-html requires an HTML string");
			return false;
		}
		if (nargs >= 2 && args[1].kind != EGFX_VAL_NIL)
			val_to_cstr(&args[1], &base, &tmp_base);
		bool ok = etaf_wv_load_html(p->wv, html, base);
		free(tmp_html);
		free(tmp_base);
		*out_result = mk_bool(ok);
		return true;
	}

	if (strcmp(method, "back") == 0) {
		*out_result = mk_bool(etaf_wv_go_back(p->wv));
		return true;
	}

	if (strcmp(method, "forward") == 0) {
		*out_result = mk_bool(etaf_wv_go_forward(p->wv));
		return true;
	}

	if (strcmp(method, "reload") == 0) {
		*out_result = mk_bool(etaf_wv_reload(p->wv));
		return true;
	}

	if (strcmp(method, "stop") == 0) {
		*out_result = mk_bool(etaf_wv_stop(p->wv));
		return true;
	}

	if (strcmp(method, "set-zoom") == 0) {
		if (nargs < 1) {
			snprintf(err_buf, err_cap, "set-zoom requires a numeric factor");
			return false;
		}
		double z = val_to_double(&args[0], 1.0);
		*out_result = mk_bool(etaf_wv_set_zoom(p->wv, z));
		return true;
	}

	if (strcmp(method, "get-zoom") == 0) {
		*out_result = mk_double(etaf_wv_get_zoom(p->wv));
		return true;
	}

	if (strcmp(method, "eval-js") == 0) {
		const char *script = NULL;
		char *tmp = NULL;
		int64_t req_id = 0;
		if (nargs >= 2) {
			req_id = val_to_int64(&args[0], 0);
			if (!val_to_cstr(&args[1], &script, &tmp)) {
				snprintf(err_buf, err_cap, "eval-js requires (req-id script)");
				return false;
			}
		} else if (nargs == 1 && val_to_cstr(&args[0], &script, &tmp)) {
			req_id = 0;
		} else {
			snprintf(err_buf, err_cap, "eval-js requires a script string");
			return false;
		}
		bool ok = etaf_wv_eval_js(p->wv, req_id, script);
		free(tmp);
		*out_result = mk_bool(ok);
		return true;
	}

	if (strcmp(method, "find") == 0) {
		const char *query = NULL;
		char *tmp = NULL;
		if (nargs < 1 || !val_to_cstr(&args[0], &query, &tmp)) {
			snprintf(err_buf, err_cap, "find requires a query string");
			return false;
		}
		bool backward = nargs >= 2 ? val_to_bool(&args[1]) : false;
		bool case_sens = nargs >= 3 ? val_to_bool(&args[2]) : false;
		bool ok = etaf_wv_find(p->wv, query, backward, case_sens);
		free(tmp);
		*out_result = mk_bool(ok);
		return true;
	}

	if (strcmp(method, "find-clear") == 0) {
		*out_result = mk_bool(etaf_wv_find_clear(p->wv));
		return true;
	}

	if (strcmp(method, "focus") == 0) {
		bool web_p = nargs >= 1 ? val_to_bool(&args[0]) : true;
		*out_result = mk_bool(etaf_wv_focus(p->wv, web_p));
		return true;
	}

	if (strcmp(method, "focused-p") == 0) {
		*out_result = mk_bool(etaf_wv_is_focused(p->wv));
		return true;
	}

	if (strcmp(method, "url") == 0) {
		*out_result = mk_str_owned(etaf_wv_copy_url(p->wv));
		return true;
	}

	if (strcmp(method, "title") == 0) {
		*out_result = mk_str_owned(etaf_wv_copy_title(p->wv));
		return true;
	}

	if (strcmp(method, "loading-p") == 0) {
		*out_result = mk_bool(etaf_wv_is_loading(p->wv));
		return true;
	}

	if (strcmp(method, "can-go-back-p") == 0) {
		*out_result = mk_bool(etaf_wv_can_go_back(p->wv));
		return true;
	}

	if (strcmp(method, "can-go-forward-p") == 0) {
		*out_result = mk_bool(etaf_wv_can_go_forward(p->wv));
		return true;
	}

	if (strcmp(method, "engine") == 0) {
		*out_result = mk_sym_ref(etaf_wv_backend_name());
		return true;
	}

	snprintf(err_buf, err_cap, "Unknown etaf-webview method: %s", method);
	return false;
}

static const egfx_provider_vtable_t g_wv_vtable = {
	.abi_version  = EGFX_ABI_VERSION,
	.name         = "etaf-webview",
	.create       = wv_prov_create,
	.resize       = wv_prov_resize,
	.render       = NULL, /* Pure OS native child-view container (EGFX_GPU_NONE) */
	.grab_rgba    = NULL,
	.on_input     = NULL,
	.destroy      = wv_prov_destroy,
	.needs_redraw = NULL,
	.call         = wv_prov_call,
};

/* -------------------------------------------------------------------------
   Emacs dynamic module entry points
   ------------------------------------------------------------------------- */

static emacs_value
e_sym (emacs_env *env, const char *name)
{
	return env->intern(env, name);
}

static emacs_value
f_native_available_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return e_sym(env, etaf_wv_backend_available() ? "t" : "nil");
}

static emacs_value
f_native_engine (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return e_sym(env, etaf_wv_backend_name());
}

static emacs_value
f_native_register_egfx (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1 || !env->is_not_nil(env, args[0]))
		return e_sym(env, "nil");
	const egfx_host_api_t *api =
		(const egfx_host_api_t *) env->get_user_ptr(env, args[0]);
	if (!api || api->abi_version != EGFX_ABI_VERSION || !api->register_provider)
		return e_sym(env, "nil");
	bool ok = api->register_provider(&g_wv_vtable);
	return e_sym(env, ok ? "t" : "nil");
}

static void
bind_fn (emacs_env *env, const char *name, ptrdiff_t min_a, ptrdiff_t max_a,
         emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *),
         const char *doc)
{
	emacs_value f = env->make_function(env, min_a, max_a, fn, doc, NULL);
	emacs_value a[2] = { e_sym(env, name), f };
	env->funcall(env, e_sym(env, "fset"), 2, a);
}

int
emacs_module_init (struct emacs_runtime *ert)
{
	if ((size_t) ert->size < sizeof *ert)
		return 1;
	emacs_env *env = ert->get_environment(ert);
	if (!env)
		return 1;

	bind_fn(env, "etaf-browser--native-available-p", 0, 0,
	        f_native_available_p,
	        "Return non-nil when the platform native WebView engine is available.");
	bind_fn(env, "etaf-browser--native-engine", 0, 0,
	        f_native_engine,
	        "Return the platform native WebView engine symbol.");
	bind_fn(env, "etaf-browser--native-register-egfx", 1, 1,
	        f_native_register_egfx,
	        "Register the `etaf-webview' container provider with `egfx' via ABI-HANDLE.");

	emacs_value feat[1] = { e_sym(env, "etaf-browser-webview") };
	env->funcall(env, e_sym(env, "provide"), 1, feat);
	return 0;
}
