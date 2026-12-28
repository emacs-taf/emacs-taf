/* etaf-video-mpv.c --- Cross-platform libmpv bridge for ETAF native media  -*- c-file-style: "linux" -*-

   Pure portable C11 dynamic module: loads libmpv dynamically at runtime
   (macOS dylib, Linux so, Windows dll) so compilation requires only
   `emacs-module.h' (and optional `egfx_abi.h' for GPU hosting).  Hardware GPU
   surfaces delegate OS windowing, clipping, Z-order and offscreen snapshots to
   `egfx' via its zero-link C Provider ABI (`"etaf-mpv"'); software fallback
   renders via `MPV_RENDER_API_TYPE_SW' with a 64-byte aligned 4-byte pixel
   surface (`rgb0' / `bgr0').

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#ifndef _WIN32
#  ifdef __APPLE__
#    ifndef _DARWIN_C_SOURCE
#      define _DARWIN_C_SOURCE
#    endif
#  endif
#  ifndef _GNU_SOURCE
#    define _GNU_SOURCE
#  endif
#  ifndef _POSIX_C_SOURCE
#    define _POSIX_C_SOURCE 200809L
#  endif
#endif

#include <emacs-module.h>

#include <locale.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#  ifndef COBJMACROS
#    define COBJMACROS
#  endif
#  include <io.h>
#  include <malloc.h>
#  include "etaf-video-mpv-internal.h"
#  ifdef ETAF_HAS_EGFX_ABI
#    include <d3d11.h>
#    include <dxgi1_2.h>
#  endif
#  define etaf_dl_sym(lib, name) ((void *) GetProcAddress((lib), (name)))
#  define etaf_dl_close(lib) FreeLibrary(lib)
#  define etaf_unlink(path) _unlink(path)
static etaf_dl_t
etaf_dl_open (const char *path)
{
	if (!path || !path[0])
		return NULL;
	if (strchr(path, '\\') || strchr(path, '/')) {
		HMODULE h = LoadLibraryExA(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
		if (h)
			return h;
	}
	return LoadLibraryA(path);
}
#else
#  include <dlfcn.h>
#  include <errno.h>
#  include <fcntl.h>
#  include <pthread.h>
#  include <time.h>
#  include <unistd.h>
#  include "etaf-video-mpv-internal.h"
#  define etaf_dl_open(path) dlopen((path), RTLD_LAZY | RTLD_LOCAL)
#  define etaf_dl_sym(lib, name) dlsym((lib), (name))
#  define etaf_dl_close(lib) dlclose(lib)
#  define etaf_unlink(path) unlink(path)
#endif

#ifdef ETAF_HAS_EGFX_ABI
#  include "egfx_abi.h"
#endif

int plugin_is_GPL_compatible;

static etaf_mpv_api g_mpv;

static bool
etaf_mpv_try_load_one (const char *path)
{
	if (!path || !path[0])
		return false;
	etaf_dl_t lib = etaf_dl_open(path);
	if (!lib)
		return false;

	etaf_mpv_api tmp;
	memset(&tmp, 0, sizeof tmp);
	tmp.lib = lib;

#define LOAD_SYM(field, sym)                                            \
	do {                                                            \
		*(void **) (&tmp.field) = etaf_dl_sym(lib, sym);        \
		if (!tmp.field) {                                       \
			etaf_dl_close(lib);                             \
			return false;                                   \
		}                                                       \
	} while (0)

	LOAD_SYM(client_api_version, "mpv_client_api_version");
	LOAD_SYM(error_string, "mpv_error_string");
	LOAD_SYM(free_fn, "mpv_free");
	LOAD_SYM(free_node_contents, "mpv_free_node_contents");
	LOAD_SYM(create, "mpv_create");
	LOAD_SYM(initialize, "mpv_initialize");
	LOAD_SYM(terminate_destroy, "mpv_terminate_destroy");
	LOAD_SYM(set_option_string, "mpv_set_option_string");
	LOAD_SYM(command, "mpv_command");
	LOAD_SYM(set_property, "mpv_set_property");
	LOAD_SYM(set_property_string, "mpv_set_property_string");
	LOAD_SYM(get_property, "mpv_get_property");
	LOAD_SYM(get_property_string, "mpv_get_property_string");
	LOAD_SYM(wait_event, "mpv_wait_event");
	LOAD_SYM(render_context_create, "mpv_render_context_create");
	LOAD_SYM(render_context_set_update_callback,
	         "mpv_render_context_set_update_callback");
	LOAD_SYM(render_context_update, "mpv_render_context_update");
	LOAD_SYM(render_context_render, "mpv_render_context_render");
	LOAD_SYM(render_context_report_swap, "mpv_render_context_report_swap");
	LOAD_SYM(render_context_free, "mpv_render_context_free");
#undef LOAD_SYM

	tmp.loaded = 1;
	g_mpv = tmp;
	return true;
}

static bool
etaf_mpv_ensure_loaded (const char *explicit_path)
{
	if (g_mpv.loaded)
		return true;
	if (explicit_path && etaf_mpv_try_load_one(explicit_path))
		return true;
	const char *env_path = getenv("ETAF_VIDEO_MPV_LIBRARY");
	if (env_path && etaf_mpv_try_load_one(env_path))
		return true;

#if defined(__APPLE__)
	/* First probe dylibs placed alongside this Emacs dynamic module itself.  */
	{
		Dl_info info;
		if (dladdr((void *) &etaf_mpv_try_load_one, &info) && info.dli_fname) {
			const char *slash = strrchr(info.dli_fname, '/');
			if (slash) {
				size_t dir_len = (size_t) (slash - info.dli_fname) + 1;
				static const char *const names[] = {
					"libmpv.2.dylib", "libmpv.dylib", NULL
				};
				for (int i = 0; names[i]; i++) {
					char full[1024];
					if (dir_len + strlen(names[i]) + 1 < sizeof full) {
						memcpy(full, info.dli_fname, dir_len);
						strcpy(full + dir_len, names[i]);
						if (etaf_mpv_try_load_one(full))
							return true;
					}
				}
			}
		}
	}
	static const char *const candidates[] = {
		"libmpv.2.dylib",
		"/opt/homebrew/lib/libmpv.2.dylib",
		"/usr/local/lib/libmpv.2.dylib",
		"libmpv.dylib",
		"/opt/homebrew/lib/libmpv.dylib",
		"/usr/local/lib/libmpv.dylib",
		NULL
	};
#elif defined(_WIN32)
	/* First probe DLLs placed alongside this Emacs dynamic module itself.  */
	{
		HMODULE self_mod = NULL;
		if (GetModuleHandleExA(
			    GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS
			    | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
			    (LPCSTR) &etaf_mpv_try_load_one, &self_mod)
		    && self_mod) {
			char mod_dir[MAX_PATH];
			DWORD n = GetModuleFileNameA(self_mod, mod_dir, MAX_PATH);
			if (n > 0 && n < MAX_PATH) {
				char *slash = strrchr(mod_dir, '\\');
				char *fslash = strrchr(mod_dir, '/');
				if (fslash && (!slash || fslash > slash))
					slash = fslash;
				if (slash) {
					slash[1] = '\0';
					static const char *const names[] = {
						"libmpv-2.dll", "mpv-2.dll", "libmpv.dll", NULL
					};
					for (int i = 0; names[i]; i++) {
						char full[MAX_PATH + 32];
						snprintf(full, sizeof full, "%s%s", mod_dir, names[i]);
						if (etaf_mpv_try_load_one(full))
							return true;
					}
				}
			}
		}
	}
	static const char *const candidates[] = {
		"libmpv-2.dll",
		"mpv-2.dll",
		"libmpv.dll",
		"C:\\msys64\\ucrt64\\bin\\libmpv-2.dll",
		"C:\\msys64\\mingw64\\bin\\libmpv-2.dll",
		NULL
	};
#else
	/* First probe shared libraries placed alongside this dynamic module itself.  */
	{
		Dl_info info;
		if (dladdr((void *) &etaf_mpv_try_load_one, &info) && info.dli_fname) {
			const char *slash = strrchr(info.dli_fname, '/');
			if (slash) {
				size_t dir_len = (size_t) (slash - info.dli_fname) + 1;
				static const char *const names[] = {
					"libmpv.so.2", "libmpv.so.1", "libmpv.so", NULL
				};
				for (int i = 0; names[i]; i++) {
					char full[1024];
					if (dir_len + strlen(names[i]) + 1 < sizeof full) {
						memcpy(full, info.dli_fname, dir_len);
						strcpy(full + dir_len, names[i]);
						if (etaf_mpv_try_load_one(full))
							return true;
					}
				}
			}
		}
	}
	static const char *const candidates[] = {
		"libmpv.so.2",
		"libmpv.so.1",
		"libmpv.so",
		NULL
	};
#endif
	for (int i = 0; candidates[i]; i++) {
		if (etaf_mpv_try_load_one(candidates[i]))
			return true;
	}
	return false;
}

/* -------------------------------------------------------------------------
   Per-instance handle with aligned scratch buffers
   ------------------------------------------------------------------------- */

#define ETAF_MPV_RING_SLOTS 12

typedef struct {
	mpv_handle *mpv;
	mpv_render_context *render;
	atomic_int needs_render;
	atomic_int destroyed;
	atomic_int mpv_refs;
	atomic_int struct_refs;
	uint64_t pending_token;
	uint8_t *sw_buf;
	size_t sw_cap;
	uint8_t *out_buf;
	size_t out_cap;
	atomic_int async_active;
	atomic_int async_worker_cleanup;
	bool sync_inited;
#ifdef _WIN32
	HANDLE render_thread;
	CRITICAL_SECTION sw_mu;
	CRITICAL_SECTION render_mu;
	CONDITION_VARIABLE render_cv;
#else
	pthread_t render_thread;
	pthread_mutex_t sw_mu;
	pthread_mutex_t render_mu;
	pthread_cond_t render_cv;
#  ifndef __APPLE__
	bool cond_monotonic;
#  endif
#endif
	int async_stop;
	int async_dirty;
	int async_force;
	int async_w;
	int async_h;
	char async_prefix[512];
	int async_write_slot;
	int async_ready_slot;
	uint64_t async_ready_seq;
	uint64_t async_taken_seq;
	int async_pinned_a;
	int async_pinned_b;
	int64_t async_min_interval_ns;
	int64_t async_last_render_ns;
} etaf_mpv_ctx;

#ifdef _WIN32
static inline void etaf_sw_lock (etaf_mpv_ctx *c) { EnterCriticalSection(&c->sw_mu); }
static inline void etaf_sw_unlock (etaf_mpv_ctx *c) { LeaveCriticalSection(&c->sw_mu); }
static inline void etaf_mu_lock (etaf_mpv_ctx *c) { EnterCriticalSection(&c->render_mu); }
static inline void etaf_mu_unlock (etaf_mpv_ctx *c) { LeaveCriticalSection(&c->render_mu); }
static inline void etaf_cv_signal (etaf_mpv_ctx *c) { WakeConditionVariable(&c->render_cv); }
#else
static inline void etaf_sw_lock (etaf_mpv_ctx *c) { pthread_mutex_lock(&c->sw_mu); }
static inline void etaf_sw_unlock (etaf_mpv_ctx *c) { pthread_mutex_unlock(&c->sw_mu); }
static inline void etaf_mu_lock (etaf_mpv_ctx *c) { pthread_mutex_lock(&c->render_mu); }
static inline void etaf_mu_unlock (etaf_mpv_ctx *c) { pthread_mutex_unlock(&c->render_mu); }
static inline void etaf_cv_signal (etaf_mpv_ctx *c) { pthread_cond_signal(&c->render_cv); }
#endif

static bool
etaf_mpv_ctx_init_sync (etaf_mpv_ctx *ctx)
{
#ifdef _WIN32
	InitializeCriticalSection(&ctx->sw_mu);
	InitializeCriticalSection(&ctx->render_mu);
	InitializeConditionVariable(&ctx->render_cv);
	ctx->sync_inited = true;
	return true;
#else
	if (pthread_mutex_init(&ctx->sw_mu, NULL) != 0)
		return false;
	if (pthread_mutex_init(&ctx->render_mu, NULL) != 0) {
		pthread_mutex_destroy(&ctx->sw_mu);
		return false;
	}
	pthread_condattr_t attr;
	if (pthread_condattr_init(&attr) != 0) {
		pthread_mutex_destroy(&ctx->render_mu);
		pthread_mutex_destroy(&ctx->sw_mu);
		return false;
	}
#  if defined(CLOCK_MONOTONIC) && !defined(__APPLE__)
	ctx->cond_monotonic = (pthread_condattr_setclock(&attr, CLOCK_MONOTONIC) == 0);
#  endif
	int rc = pthread_cond_init(&ctx->render_cv, &attr);
	pthread_condattr_destroy(&attr);
	if (rc != 0) {
		pthread_mutex_destroy(&ctx->render_mu);
		pthread_mutex_destroy(&ctx->sw_mu);
		return false;
	}
	ctx->sync_inited = true;
	return true;
#endif
}

static void
etaf_mpv_ctx_destroy_sync (etaf_mpv_ctx *ctx)
{
	if (!ctx || !ctx->sync_inited)
		return;
	ctx->sync_inited = false;
#ifdef _WIN32
	DeleteCriticalSection(&ctx->render_mu);
	DeleteCriticalSection(&ctx->sw_mu);
#else
	pthread_cond_destroy(&ctx->render_cv);
	pthread_mutex_destroy(&ctx->render_mu);
	pthread_mutex_destroy(&ctx->sw_mu);
#endif
}

#ifdef _WIN32
static INIT_ONCE g_locale_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK
etaf_mpv_init_locale_cb (PINIT_ONCE once, PVOID param, PVOID *ctx)
{
	(void) once;
	(void) param;
	(void) ctx;
	const char *cur = setlocale(LC_NUMERIC, NULL);
	if (!cur || (strcmp(cur, "C") != 0 && strcmp(cur, "POSIX") != 0))
		setlocale(LC_NUMERIC, "C");
	return TRUE;
}

static void
etaf_mpv_ensure_c_numeric_locale (void)
{
	InitOnceExecuteOnce(&g_locale_once, etaf_mpv_init_locale_cb, NULL, NULL);
}
#else
static pthread_once_t g_locale_once = PTHREAD_ONCE_INIT;

static void
etaf_mpv_init_locale_once (void)
{
	const char *cur = setlocale(LC_NUMERIC, NULL);
	if (!cur || (strcmp(cur, "C") != 0 && strcmp(cur, "POSIX") != 0))
		setlocale(LC_NUMERIC, "C");
}

static void
etaf_mpv_ensure_c_numeric_locale (void)
{
	pthread_once(&g_locale_once, etaf_mpv_init_locale_once);
}
#endif

static void *
etaf_aligned_alloc64 (size_t size)
{
	if (size == 0)
		return NULL;
#ifdef _WIN32
	return _aligned_malloc(size, 64);
#else
	void *p = NULL;
	if (posix_memalign(&p, 64, size) != 0)
		return NULL;
	return p;
#endif
}

static void
etaf_aligned_free64 (void *p)
{
	if (!p)
		return;
#ifdef _WIN32
	_aligned_free(p);
#else
	free(p);
#endif
}

static bool
etaf_mpv_ensure_sw_buf (etaf_mpv_ctx *ctx, size_t need)
{
	if (ctx->sw_cap >= need)
		return true;
	uint8_t *buf = etaf_aligned_alloc64(need);
	if (!buf)
		return false;
	etaf_aligned_free64(ctx->sw_buf);
	ctx->sw_buf = buf;
	ctx->sw_cap = need;
	return true;
}

static bool
etaf_mpv_ensure_out_buf (etaf_mpv_ctx *ctx, size_t need)
{
	if (ctx->out_cap >= need)
		return true;
	uint8_t *buf = malloc(need);
	if (!buf)
		return false;
	free(ctx->out_buf);
	ctx->out_buf = buf;
	ctx->out_cap = need;
	return true;
}

static void
etaf_mpv_on_render_update (void *cb_ctx)
{
	etaf_mpv_ctx *ctx = (etaf_mpv_ctx *) cb_ctx;
	if (!ctx)
		return;
	atomic_store_explicit(&ctx->needs_render, 1, memory_order_release);
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire)) {
		etaf_mu_lock(ctx);
		ctx->async_dirty = 1;
		etaf_cv_signal(ctx);
		etaf_mu_unlock(ctx);
	}
}

static void
etaf_mpv_drop_mpv_ref (etaf_mpv_ctx *ctx)
{
	if (!ctx)
		return;
	if (atomic_fetch_sub_explicit(&ctx->mpv_refs, 1, memory_order_acq_rel) == 1) {
		if (ctx->render) {
			g_mpv.render_context_free(ctx->render);
			ctx->render = NULL;
		}
		if (ctx->mpv) {
			g_mpv.terminate_destroy(ctx->mpv);
			ctx->mpv = NULL;
		}
		etaf_aligned_free64(ctx->sw_buf);
		ctx->sw_buf = NULL;
		ctx->sw_cap = 0;
		free(ctx->out_buf);
		ctx->out_buf = NULL;
		ctx->out_cap = 0;
	}
}

static void
etaf_mpv_drop_struct_ref (etaf_mpv_ctx *ctx)
{
	if (!ctx)
		return;
	if (atomic_fetch_sub_explicit(&ctx->struct_refs, 1, memory_order_acq_rel) == 1) {
		etaf_mpv_ctx_destroy_sync(ctx);
		free(ctx);
	}
}

#ifdef ETAF_HAS_EGFX_ABI
/* -------------------------------------------------------------------------
   egfx C Provider ("etaf-mpv"): zero-link native GPU video provider
   ------------------------------------------------------------------------- */

#define ETAF_MPV_PENDING_CAP 64

typedef struct {
	uint64_t token;
	etaf_mpv_ctx *ctx;
} etaf_mpv_pending_slot;

#ifdef _WIN32
static SRWLOCK g_pending_mu = SRWLOCK_INIT;
static inline void etaf_pending_lock (void) { AcquireSRWLockExclusive(&g_pending_mu); }
static inline void etaf_pending_unlock (void) { ReleaseSRWLockExclusive(&g_pending_mu); }
#else
static pthread_mutex_t g_pending_mu = PTHREAD_MUTEX_INITIALIZER;
static inline void etaf_pending_lock (void) { pthread_mutex_lock(&g_pending_mu); }
static inline void etaf_pending_unlock (void) { pthread_mutex_unlock(&g_pending_mu); }
#endif

static etaf_mpv_pending_slot g_pending_binds[ETAF_MPV_PENDING_CAP];
static uint64_t g_next_bind_token = 1;

static uint64_t
etaf_mpv_pending_insert (etaf_mpv_ctx *ctx)
{
	etaf_pending_lock();
	for (int i = 0; i < ETAF_MPV_PENDING_CAP; i++) {
		if (g_pending_binds[i].token == 0) {
			uint64_t tok = g_next_bind_token++;
			if (tok == 0)
				tok = g_next_bind_token++;
			atomic_fetch_add_explicit(&ctx->mpv_refs, 1, memory_order_relaxed);
			atomic_fetch_add_explicit(&ctx->struct_refs, 1, memory_order_relaxed);
			ctx->pending_token = tok;
			g_pending_binds[i].token = tok;
			g_pending_binds[i].ctx = ctx;
			etaf_pending_unlock();
			return tok;
		}
	}
	etaf_pending_unlock();
	return 0;
}

static etaf_mpv_ctx *
etaf_mpv_pending_claim (uint64_t token)
{
	if (token == 0)
		return NULL;
	etaf_mpv_ctx *claimed = NULL;
	bool dead = false;
	etaf_pending_lock();
	for (int i = 0; i < ETAF_MPV_PENDING_CAP; i++) {
		if (g_pending_binds[i].token == token) {
			claimed = g_pending_binds[i].ctx;
			g_pending_binds[i].token = 0;
			g_pending_binds[i].ctx = NULL;
			if (claimed) {
				claimed->pending_token = 0;
				dead = atomic_load_explicit(&claimed->destroyed,
				                            memory_order_acquire) != 0;
			}
			break;
		}
	}
	etaf_pending_unlock();
	if (claimed && dead) {
		etaf_mpv_drop_mpv_ref(claimed);
		etaf_mpv_drop_struct_ref(claimed);
		return NULL;
	}
	return claimed;
}

static bool
etaf_mpv_pending_cancel (etaf_mpv_ctx *ctx)
{
	if (!ctx)
		return false;
	bool found = false;
	etaf_pending_lock();
	uint64_t tok = ctx->pending_token;
	if (tok != 0) {
		for (int i = 0; i < ETAF_MPV_PENDING_CAP; i++) {
			if (g_pending_binds[i].token == tok && g_pending_binds[i].ctx == ctx) {
				g_pending_binds[i].token = 0;
				g_pending_binds[i].ctx = NULL;
				ctx->pending_token = 0;
				found = true;
				break;
			}
		}
	}
	etaf_pending_unlock();
	return found;
}

#if defined(_WIN32) && defined(ETAF_HAS_EGFX_ABI)
static const GUID ETAF_IID_ID3D11Texture2D = {
	0x6f15aaf2, 0xd208, 0x4e89, { 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c }
};
#endif

typedef struct {
	etaf_mpv_ctx *ctx;
	mpv_render_context *mpv_rc;
#ifdef __APPLE__
	etaf_mpv_macos_gpu_t *macos_gpu;
#endif
#ifdef _WIN32
	ID3D11Device *d3d_dev;
	ID3D11DeviceContext *d3d_ctx;
	IDXGISwapChain1 *dxgi_sc;
	bool d3d11_mode;
#endif
	egfx_surface_t *surf;
	const egfx_host_api_t *host;
	void *frame_raw;
	uint8_t *frame_buf;
	size_t frame_cap;
	int last_w;
	int last_h;
	bool has_frame;
	atomic_int alive;
	atomic_int dirty;
} etaf_mpv_provider_state;

static void
etaf_mpv_provider_on_update (void *cb_ctx)
{
	etaf_mpv_provider_state *st = (etaf_mpv_provider_state *) cb_ctx;
	if (!st || !atomic_load_explicit(&st->alive, memory_order_acquire))
		return;
	atomic_store_explicit(&st->dirty, 1, memory_order_release);
	if (st->host && st->host->request_redraw && st->surf)
		st->host->request_redraw(st->surf);
}

static void
etaf_mpv_provider_resize (void *user, int phys_w, int phys_h, double scale)
{
	(void) phys_w;
	(void) phys_h;
	(void) scale;
	etaf_mpv_provider_state *st = (etaf_mpv_provider_state *) user;
	if (!st || !atomic_load_explicit(&st->alive, memory_order_acquire))
		return;
	atomic_store_explicit(&st->dirty, 1, memory_order_release);
}

static bool
etaf_mpv_provider_needs_redraw (void *user)
{
	etaf_mpv_provider_state *st = (etaf_mpv_provider_state *) user;
	if (!st || !atomic_load_explicit(&st->alive, memory_order_acquire))
		return false;
	return atomic_load_explicit(&st->dirty, memory_order_acquire) != 0;
}

static bool
etaf_mpv_provider_ensure_buf (etaf_mpv_provider_state *st, size_t need)
{
	if (st->frame_buf && st->frame_cap >= need)
		return true;
	void *raw = malloc(need + 64u);
	if (!raw)
		return false;
	free(st->frame_raw);
	st->frame_raw = raw;
	uintptr_t p = ((uintptr_t) raw + 63u) & ~(uintptr_t) 63u;
	st->frame_buf = (uint8_t *) p;
	st->frame_cap = need;
	return true;
}

static void *
etaf_mpv_provider_create (egfx_surface_t *surf, const egfx_host_api_t *host,
                          const egfx_gpu_desc_t *gpu, const char *init_args)
{
	if (!surf || !host || !host->upload_pixels
	    || !gpu || gpu->api == EGFX_GPU_NONE
	    || !init_args || !init_args[0] || !g_mpv.loaded)
		return NULL;

	uint64_t token = (uint64_t) strtoull(init_args, NULL, 10);
	etaf_mpv_ctx *ctx = etaf_mpv_pending_claim(token);
	if (!ctx || !ctx->mpv) {
		if (ctx) {
			etaf_mpv_drop_mpv_ref(ctx);
			etaf_mpv_drop_struct_ref(ctx);
		}
		return NULL;
	}

	etaf_mpv_provider_state *st = calloc(1, sizeof *st);
	if (!st) {
		etaf_mpv_drop_mpv_ref(ctx);
		etaf_mpv_drop_struct_ref(ctx);
		return NULL;
	}
	st->ctx = ctx;
	st->surf = surf;
	st->host = host;
	atomic_init(&st->alive, 1);
	atomic_init(&st->dirty, 1);

#ifdef __APPLE__
	/* Zero-copy VideoToolbox -> IOSurface -> Metal GPU path on macOS:
	   keeps egfx 100% pure Metal with zero CPU YUV conversion or scaling. */
	if (gpu->api == EGFX_GPU_METAL && gpu->metal_device && gpu->metal_layer) {
		st->macos_gpu = etaf_mpv_macos_gpu_create(
			&g_mpv, ctx->mpv, gpu->metal_device, gpu->metal_layer,
			etaf_mpv_provider_on_update, st);
		if (st->macos_gpu)
			return st;
	}
#endif

#ifdef _WIN32
	/* Zero-copy D3D11VA -> ID3D11Texture2D official libmpv D3D11 path on Windows
	   (supported in libmpv 0.39+ with zero OpenGL and zero CPU scaling). */
	if (gpu->api == EGFX_GPU_D3D11 && gpu->d3d11_device
	    && gpu->d3d11_context && gpu->dxgi_swapchain) {
		etaf_mpv_d3d11_init_params d3d_init = { .device = gpu->d3d11_device };
		etaf_mpv_render_param d3d_params[] = {
			{ ETAF_MPV_RP_API_TYPE, (void *) "d3d11" },
			{ ETAF_MPV_RP_D3D11_INIT_PARAMS, &d3d_init },
			{ ETAF_MPV_RP_INVALID, NULL },
		};
		if (g_mpv.render_context_create(&st->mpv_rc, ctx->mpv, d3d_params) >= 0
		    && st->mpv_rc) {
			st->d3d_dev = (ID3D11Device *) gpu->d3d11_device;
			st->d3d_ctx = (ID3D11DeviceContext *) gpu->d3d11_context;
			st->dxgi_sc = (IDXGISwapChain1 *) gpu->dxgi_swapchain;
			st->d3d11_mode = true;
			g_mpv.render_context_set_update_callback(
				st->mpv_rc, etaf_mpv_provider_on_update, st);
			return st;
		}
		st->mpv_rc = NULL;
	}
#endif

	/* Portable zero-OpenGL fallback (Linux / older libmpv): copyback hwdec +
	   integer libswscale at logical viewport resolution, upscaled on GPU. */
	g_mpv.set_property_string(ctx->mpv, "hwdec", "auto-copy");
	g_mpv.set_property_string(ctx->mpv, "sws-allow-zimg", "no");
	g_mpv.set_property_string(ctx->mpv, "sws-scaler", "fast-bilinear");
	g_mpv.set_property_string(ctx->mpv, "sws-fast", "yes");

	etaf_mpv_render_param params[] = {
		{ ETAF_MPV_RP_API_TYPE, (void *) "sw" },
		{ ETAF_MPV_RP_INVALID, NULL }
	};
	if (g_mpv.render_context_create(&st->mpv_rc, ctx->mpv, params) < 0 || !st->mpv_rc) {
		free(st);
		etaf_mpv_drop_mpv_ref(ctx);
		etaf_mpv_drop_struct_ref(ctx);
		return NULL;
	}

	g_mpv.render_context_set_update_callback(
		st->mpv_rc, etaf_mpv_provider_on_update, st);
	return st;
}

static bool
etaf_mpv_provider_render (void *user, int phys_w, int phys_h, bool visible)
{
	etaf_mpv_provider_state *st = (etaf_mpv_provider_state *) user;
	if (!st || !atomic_load_explicit(&st->alive, memory_order_acquire))
		return false;

	atomic_store_explicit(&st->dirty, 0, memory_order_release);

#ifdef __APPLE__
	if (st->macos_gpu) {
		bool swapped = false;
		bool ok = etaf_mpv_macos_gpu_render(st->macos_gpu, phys_w, phys_h,
		                                    visible, &swapped);
		if (!visible && swapped && st->host && st->host->report_presented && st->surf)
			st->host->report_presented(st->surf);
		return ok;
	}
#endif

	if (!st->mpv_rc)
		return false;

	uint64_t flags = g_mpv.render_context_update(st->mpv_rc);
	if (!visible || phys_w <= 0 || phys_h <= 0) {
		/* Hidden/occluded: drain pending video frames with zero GPU work so
		   audio clocks, decoder queues, and opening-frame counters advance. */
		if (flags & ETAF_MPV_RENDER_UPDATE_FRAME) {
			int skip = 1;
			int block = 0;
			etaf_mpv_render_param rp[] = {
				{ ETAF_MPV_RP_SKIP_RENDERING, &skip },
				{ ETAF_MPV_RP_BLOCK_FOR_TARGET_TIME, &block },
				{ ETAF_MPV_RP_INVALID, NULL }
			};
			if (g_mpv.render_context_render(st->mpv_rc, rp) >= 0) {
				g_mpv.render_context_report_swap(st->mpv_rc);
				if (st->host && st->host->report_presented && st->surf)
					st->host->report_presented(st->surf);
			}
		}
		return false;
	}

#ifdef _WIN32
	if (st->d3d11_mode && st->dxgi_sc) {
		bool need_render = (flags & ETAF_MPV_RENDER_UPDATE_FRAME) != 0
			|| !st->has_frame || st->last_w != phys_w || st->last_h != phys_h;
		if (!need_render)
			return false;
		ID3D11Texture2D *backbuf = NULL;
		if (SUCCEEDED(IDXGISwapChain1_GetBuffer(
				st->dxgi_sc, 0, &ETAF_IID_ID3D11Texture2D, (void **) &backbuf))
		    && backbuf) {
			etaf_mpv_d3d11_fbo fbo = { .tex = backbuf };
			int block = 0;
			etaf_mpv_render_param rp[] = {
				{ ETAF_MPV_RP_D3D11_FBO, &fbo },
				{ ETAF_MPV_RP_BLOCK_FOR_TARGET_TIME, &block },
				{ ETAF_MPV_RP_INVALID, NULL }
			};
			int rc = g_mpv.render_context_render(st->mpv_rc, rp);
			ID3D11Texture2D_Release(backbuf);
			if (rc >= 0) {
				HRESULT phr = IDXGISwapChain1_Present(st->dxgi_sc, 0, 0);
				g_mpv.render_context_report_swap(st->mpv_rc);
				if (phr == DXGI_ERROR_DEVICE_REMOVED
				    || phr == DXGI_ERROR_DEVICE_RESET) {
					st->d3d11_mode = false;
					st->dxgi_sc = NULL;
					return false;
				}
				if (FAILED(phr))
					return false;
				st->last_w = phys_w;
				st->last_h = phys_h;
				st->has_frame = true;
				return true;
			}
		}
		return false;
	}
#endif

	/* Software fallback: render at logical resolution (never 2x HiDPI on CPU)
	   and let egfx's native GPU pixel blitter upscale cleanly on the GPU. */
	double scale = 1.0;
	if (st->host && st->host->get_surface_state) {
		egfx_surface_state_t sstate;
		memset(&sstate, 0, sizeof sstate);
		st->host->get_surface_state(st->surf, &sstate);
		if (sstate.scale >= 1.0 && sstate.scale <= 4.0)
			scale = sstate.scale;
	}
	int sw_w = (int) ((double) phys_w / scale + 0.5);
	int sw_h = (int) ((double) phys_h / scale + 0.5);
	if (sw_w < 1) sw_w = 1;
	if (sw_h < 1) sw_h = 1;

	bool need_render = (flags & ETAF_MPV_RENDER_UPDATE_FRAME) != 0
		|| !st->has_frame || st->last_w != sw_w || st->last_h != sw_h;
	if (need_render) {
		size_t stride = (((size_t) sw_w * 4u) + 63u) & ~(size_t) 63u;
		size_t need = stride * (size_t) sw_h;
		if (etaf_mpv_provider_ensure_buf(st, need)) {
			int size[2] = { sw_w, sw_h };
			int block = 0;
			etaf_mpv_render_param rp[] = {
				{ ETAF_MPV_RP_SW_SIZE, size },
				{ ETAF_MPV_RP_SW_FORMAT, (void *) "rgba" },
				{ ETAF_MPV_RP_SW_STRIDE, &stride },
				{ ETAF_MPV_RP_SW_POINTER, st->frame_buf },
				{ ETAF_MPV_RP_BLOCK_FOR_TARGET_TIME, &block },
				{ ETAF_MPV_RP_INVALID, NULL }
			};
			if (g_mpv.render_context_render(st->mpv_rc, rp) >= 0) {
				g_mpv.render_context_report_swap(st->mpv_rc);
				st->host->upload_pixels(st->surf, st->frame_buf, sw_w, sw_h,
				                        (int) stride, EGFX_PIXEL_RGBA8);
				st->last_w = sw_w;
				st->last_h = sw_h;
				st->has_frame = true;
			}
		}
	}
	/* Return false so egfx_dispatch presents the staged RGBA frame via the
	   surface's native Metal / Direct3D 11 / Vulkan pixel blitter. */
	return false;
}

static bool
etaf_mpv_provider_grab_rgba (void *user, int w, int h, uint8_t *dst_rgba)
{
	etaf_mpv_provider_state *st = (etaf_mpv_provider_state *) user;
	if (!st || !dst_rgba || w <= 0 || h <= 0
	    || !atomic_load_explicit(&st->alive, memory_order_acquire))
		return false;
#ifdef __APPLE__
	if (st->macos_gpu)
		return etaf_mpv_macos_gpu_grab_rgba(st->macos_gpu, w, h, dst_rgba);
#endif
	return false;
}

static void
etaf_mpv_provider_destroy (void *user)
{
	etaf_mpv_provider_state *st = (etaf_mpv_provider_state *) user;
	if (!st)
		return;
	atomic_store_explicit(&st->alive, 0, memory_order_release);
#ifdef __APPLE__
	if (st->macos_gpu) {
		etaf_mpv_macos_gpu_destroy(st->macos_gpu);
		st->macos_gpu = NULL;
	}
#endif
	if (st->mpv_rc) {
		g_mpv.render_context_set_update_callback(st->mpv_rc, NULL, NULL);
		g_mpv.render_context_free(st->mpv_rc);
		st->mpv_rc = NULL;
	}
	free(st->frame_raw);
	st->frame_raw = NULL;
	st->frame_buf = NULL;
	etaf_mpv_ctx *ctx = st->ctx;
	st->ctx = NULL;
	free(st);
	if (ctx) {
		etaf_mpv_drop_mpv_ref(ctx);
		etaf_mpv_drop_struct_ref(ctx);
	}
}

static const egfx_provider_vtable_t g_etaf_mpv_vtable = {
	.abi_version  = EGFX_ABI_VERSION,
	.name         = "etaf-mpv",
	.create       = etaf_mpv_provider_create,
	.resize       = etaf_mpv_provider_resize,
	.render       = etaf_mpv_provider_render,
	.grab_rgba    = etaf_mpv_provider_grab_rgba,
	.on_input     = NULL,
	.destroy      = etaf_mpv_provider_destroy,
	.needs_redraw = etaf_mpv_provider_needs_redraw,
};
#endif /* ETAF_HAS_EGFX_ABI */

static void
etaf_mpv_unlink_ring_files (const char *prefix)
{
	if (!prefix || !prefix[0])
		return;
	for (int i = 0; i < ETAF_MPV_RING_SLOTS; i++) {
		char path[560];
		snprintf(path, sizeof path, "%s-%d.tif", prefix, i);
		etaf_unlink(path);
	}
}

static void
etaf_mpv_teardown (etaf_mpv_ctx *ctx)
{
	if (!ctx)
		return;
	if (atomic_exchange_explicit(&ctx->destroyed, 1, memory_order_acq_rel) != 0)
		return;
	if (ctx->render)
		g_mpv.render_context_set_update_callback(ctx->render, NULL, NULL);
	if (atomic_exchange_explicit(&ctx->async_active, 0, memory_order_acq_rel)) {
		etaf_mu_lock(ctx);
		ctx->async_stop = 1;
		etaf_cv_signal(ctx);
		etaf_mu_unlock(ctx);
		bool joined = true;
#ifdef _WIN32
		if (ctx->render_thread) {
			DWORD wr = WaitForSingleObject(ctx->render_thread, 4000);
			CloseHandle(ctx->render_thread);
			ctx->render_thread = NULL;
			if (wr != WAIT_OBJECT_0) {
				joined = false;
				/* Worker thread still holds its own mpv_refs and struct_refs;
				   defer ring-file cleanup and destruction until it exits. */
				atomic_store_explicit(&ctx->async_worker_cleanup, 1,
				                      memory_order_release);
			}
		}
#else
		pthread_join(ctx->render_thread, NULL);
#endif
		if (joined)
			etaf_mpv_unlink_ring_files(ctx->async_prefix);
	}
#ifdef ETAF_HAS_EGFX_ABI
	if (etaf_mpv_pending_cancel(ctx)) {
		etaf_mpv_drop_mpv_ref(ctx);
		etaf_mpv_drop_struct_ref(ctx);
	}
#endif
	etaf_mpv_drop_mpv_ref(ctx);
}

static void
etaf_mpv_finalize (void *ptr)
{
	etaf_mpv_ctx *ctx = (etaf_mpv_ctx *) ptr;
	if (ctx) {
		etaf_mpv_teardown(ctx);
		etaf_mpv_drop_struct_ref(ctx);
	}
}

/* -------------------------------------------------------------------------
   Emacs value conversion helpers
   ------------------------------------------------------------------------- */

static inline bool
etaf_env_exit_p (emacs_env *env)
{
	return env->non_local_exit_check(env) != emacs_funcall_exit_return;
}

#define ETAF_RET_ON_EXIT(env, ret)                \
	do {                                      \
		if (etaf_env_exit_p(env))         \
			return (ret);             \
	} while (0)

#define ETAF_GOTO_ON_EXIT(env, label)             \
	do {                                      \
		if (etaf_env_exit_p(env))         \
			goto label;               \
	} while (0)

static char *
etaf_copy_lisp_string (emacs_env *env, emacs_value val)
{
	ptrdiff_t size = 0;
	if (!env->copy_string_contents(env, val, NULL, &size)
	    || etaf_env_exit_p(env) || size <= 0)
		return NULL;
	char *buf = malloc((size_t) size);
	if (!buf)
		return NULL;
	if (!env->copy_string_contents(env, val, buf, &size)
	    || etaf_env_exit_p(env)) {
		free(buf);
		return NULL;
	}
	return buf;
}

static emacs_value
etaf_intern (emacs_env *env, const char *name)
{
	if (etaf_env_exit_p(env))
		return NULL;
	return env->intern(env, name);
}

static emacs_value
etaf_cons (emacs_env *env, emacs_value car, emacs_value cdr)
{
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value Fcons = etaf_intern(env, "cons");
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value args[2] = { car, cdr };
	return env->funcall(env, Fcons, 2, args);
}

static emacs_value
etaf_make_str (emacs_env *env, const char *s)
{
	ETAF_RET_ON_EXIT(env, NULL);
	if (!s)
		return etaf_intern(env, "nil");
	return env->make_string(env, s, (ptrdiff_t) strlen(s));
}

static emacs_value
etaf_make_err_pair (emacs_env *env, intmax_t code, const char *msg)
{
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value code_val = env->make_integer(env, code);
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value msg_val = etaf_make_str(env, msg);
	ETAF_RET_ON_EXIT(env, NULL);
	return etaf_cons(env, code_val, msg_val);
}

static etaf_mpv_ctx *
etaf_extract_ctx (emacs_env *env, emacs_value arg)
{
	if (etaf_env_exit_p(env))
		return NULL;
	etaf_mpv_ctx *ctx = (etaf_mpv_ctx *) env->get_user_ptr(env, arg);
	if (etaf_env_exit_p(env))
		return NULL;
	if (!ctx || atomic_load_explicit(&ctx->destroyed, memory_order_acquire) || !ctx->mpv)
		return NULL;
	return ctx;
}

static emacs_value
etaf_mpv_node_to_lisp (emacs_env *env, const etaf_mpv_node *node)
{
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value Qt = etaf_intern(env, "t");
	ETAF_RET_ON_EXIT(env, NULL);
	if (!node)
		return Qnil;
	switch (node->format) {
	case ETAF_MPV_FORMAT_NONE:
		return Qnil;
	case ETAF_MPV_FORMAT_STRING:
	case ETAF_MPV_FORMAT_OSD_STRING:
		return etaf_make_str(env, node->u.string);
	case ETAF_MPV_FORMAT_FLAG:
		return node->u.flag ? Qt : Qnil;
	case ETAF_MPV_FORMAT_INT64:
		return env->make_integer(env, node->u.int64);
	case ETAF_MPV_FORMAT_DOUBLE:
		return env->make_float(env, node->u.double_);
	case ETAF_MPV_FORMAT_NODE_ARRAY: {
		etaf_mpv_node_list *list = node->u.list;
		emacs_value acc = Qnil;
		if (!list)
			return Qnil;
		for (int i = list->num - 1; i >= 0; i--) {
			emacs_value item = etaf_mpv_node_to_lisp(env, &list->values[i]);
			ETAF_RET_ON_EXIT(env, NULL);
			acc = etaf_cons(env, item, acc);
			ETAF_RET_ON_EXIT(env, NULL);
		}
		return acc;
	}
	case ETAF_MPV_FORMAT_NODE_MAP: {
		etaf_mpv_node_list *list = node->u.list;
		emacs_value acc = Qnil;
		if (!list)
			return Qnil;
		for (int i = list->num - 1; i >= 0; i--) {
			emacs_value k = etaf_make_str(env, list->keys[i]);
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value v = etaf_mpv_node_to_lisp(env, &list->values[i]);
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value pair = etaf_cons(env, k, v);
			ETAF_RET_ON_EXIT(env, NULL);
			acc = etaf_cons(env, pair, acc);
			ETAF_RET_ON_EXIT(env, NULL);
		}
		return acc;
	}
	case ETAF_MPV_FORMAT_BYTE_ARRAY:
		if (node->u.ba && node->u.ba->data)
			return env->make_unibyte_string(
				env, (const char *) node->u.ba->data,
				(ptrdiff_t) node->u.ba->size);
		return Qnil;
	default:
		return Qnil;
	}
}

/* -------------------------------------------------------------------------
   Exported Emacs module functions
   ------------------------------------------------------------------------- */

static emacs_value
f_available_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	char *path = NULL;
	if (nargs >= 1) {
		bool not_nil = env->is_not_nil(env, args[0]);
		ETAF_RET_ON_EXIT(env, NULL);
		if (not_nil) {
			path = etaf_copy_lisp_string(env, args[0]);
			if (etaf_env_exit_p(env)) {
				free(path);
				return NULL;
			}
		}
	}
	bool ok = etaf_mpv_ensure_loaded(path);
	free(path);
	return etaf_intern(env, ok ? "t" : "nil");
}

static emacs_value
f_version (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	if (!etaf_mpv_ensure_loaded(NULL))
		return etaf_intern(env, "nil");
	return env->make_integer(env, (intmax_t) g_mpv.client_api_version());
}

static mpv_handle *
etaf_mpv_init_handle (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                      const char *default_hwdec)
{
	/* libmpv requires LC_NUMERIC="C" before mpv_initialize.  */
	etaf_mpv_ensure_c_numeric_locale();

	mpv_handle *mpv = g_mpv.create();
	if (!mpv)
		return NULL;

	/* Sensible, low-overhead defaults for embedded GPU playback.  */
	g_mpv.set_option_string(mpv, "vo", "libmpv");
	g_mpv.set_option_string(mpv, "hwdec", default_hwdec);
	g_mpv.set_option_string(mpv, "video-timing-offset", "0");
	g_mpv.set_option_string(mpv, "scale", "bilinear");
	g_mpv.set_option_string(mpv, "dscale", "bilinear");
	g_mpv.set_option_string(mpv, "cscale", "bilinear");
	g_mpv.set_option_string(mpv, "dither", "no");
	g_mpv.set_option_string(mpv, "fbo-format", "rgba8");
	g_mpv.set_option_string(mpv, "correct-downscaling", "no");
	g_mpv.set_option_string(mpv, "linear-downscaling", "no");
	g_mpv.set_option_string(mpv, "sigmoid-upscaling", "no");
	g_mpv.set_option_string(mpv, "idle", "yes");
	g_mpv.set_option_string(mpv, "keep-open", "yes");
	g_mpv.set_option_string(mpv, "osc", "no");
	g_mpv.set_option_string(mpv, "osd-level", "0");
	g_mpv.set_option_string(mpv, "terminal", "no");
	g_mpv.set_option_string(mpv, "config", "no");
	g_mpv.set_option_string(mpv, "input-default-bindings", "no");
	g_mpv.set_option_string(mpv, "input-vo-keyboard", "no");
	g_mpv.set_option_string(mpv, "sub-auto", "fuzzy");
	g_mpv.set_option_string(mpv, "ytdl", "yes");
	g_mpv.set_option_string(mpv, "audio-client-name", "ETAF Video Player");

	/* Apply caller-provided (KEY . VALUE) string options before init.  */
	if (nargs >= 1) {
		bool has_opts = env->is_not_nil(env, args[0]);
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		if (has_opts) {
			emacs_value cur = args[0];
			emacs_value Fcar = etaf_intern(env, "car");
			ETAF_GOTO_ON_EXIT(env, fail_exit);
			emacs_value Fcdr = etaf_intern(env, "cdr");
			ETAF_GOTO_ON_EXIT(env, fail_exit);
			emacs_value Fconsp = etaf_intern(env, "consp");
			ETAF_GOTO_ON_EXIT(env, fail_exit);
			for (;;) {
				emacs_value is_cell = env->funcall(env, Fconsp, 1, &cur);
				ETAF_GOTO_ON_EXIT(env, fail_exit);
				bool cell_t = env->is_not_nil(env, is_cell);
				ETAF_GOTO_ON_EXIT(env, fail_exit);
				if (!cell_t)
					break;
				emacs_value pair = env->funcall(env, Fcar, 1, &cur);
				ETAF_GOTO_ON_EXIT(env, fail_exit);
				cur = env->funcall(env, Fcdr, 1, &cur);
				ETAF_GOTO_ON_EXIT(env, fail_exit);
				emacs_value pair_is_cell = env->funcall(env, Fconsp, 1, &pair);
				ETAF_GOTO_ON_EXIT(env, fail_exit);
				bool pair_t = env->is_not_nil(env, pair_is_cell);
				ETAF_GOTO_ON_EXIT(env, fail_exit);
				if (pair_t) {
					emacs_value k_val = env->funcall(env, Fcar, 1, &pair);
					ETAF_GOTO_ON_EXIT(env, fail_exit);
					emacs_value v_val = env->funcall(env, Fcdr, 1, &pair);
					ETAF_GOTO_ON_EXIT(env, fail_exit);
					char *k = etaf_copy_lisp_string(env, k_val);
					if (etaf_env_exit_p(env)) {
						free(k);
						goto fail_exit;
					}
					char *v = etaf_copy_lisp_string(env, v_val);
					if (etaf_env_exit_p(env)) {
						free(k);
						free(v);
						goto fail_exit;
					}
					if (k && v)
						g_mpv.set_option_string(mpv, k, v);
					free(k);
					free(v);
				}
			}
		}
	}

	if (g_mpv.initialize(mpv) < 0) {
		g_mpv.terminate_destroy(mpv);
		return NULL;
	}
	return mpv;

fail_exit:
	g_mpv.terminate_destroy(mpv);
	return NULL;
}

static emacs_value
f_create (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	if (!etaf_mpv_ensure_loaded(NULL))
		return Qnil;

	mpv_handle *mpv = etaf_mpv_init_handle(env, nargs, args, "auto-copy");
	ETAF_RET_ON_EXIT(env, NULL);
	if (!mpv)
		return Qnil;

	etaf_mpv_ctx *ctx = calloc(1, sizeof *ctx);
	if (!ctx) {
		g_mpv.terminate_destroy(mpv);
		return Qnil;
	}
	if (!etaf_mpv_ctx_init_sync(ctx)) {
		free(ctx);
		g_mpv.terminate_destroy(mpv);
		return Qnil;
	}
	ctx->mpv = mpv;
	atomic_init(&ctx->needs_render, 0);
	atomic_init(&ctx->destroyed, 0);
	atomic_init(&ctx->mpv_refs, 1);
	atomic_init(&ctx->struct_refs, 1);
	atomic_init(&ctx->async_active, 0);
	atomic_init(&ctx->async_worker_cleanup, 0);

	etaf_mpv_render_param params[] = {
		{ ETAF_MPV_RP_API_TYPE, (void *) "sw" },
		{ ETAF_MPV_RP_INVALID, NULL }
	};
	if (g_mpv.render_context_create(&ctx->render, mpv, params) < 0) {
		etaf_mpv_teardown(ctx);
		etaf_mpv_drop_struct_ref(ctx);
		return Qnil;
	}
	g_mpv.render_context_set_update_callback(
		ctx->render, etaf_mpv_on_render_update, ctx);

	emacs_value ptr = env->make_user_ptr(env, etaf_mpv_finalize, ctx);
	if (etaf_env_exit_p(env)) {
		etaf_mpv_teardown(ctx);
		etaf_mpv_drop_struct_ref(ctx);
		return NULL;
	}
	return ptr;
}

static emacs_value
f_register_egfx (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
#ifdef ETAF_HAS_EGFX_ABI
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	if (!etaf_mpv_ensure_loaded(NULL))
		return Qnil;
	bool not_nil = env->is_not_nil(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!not_nil)
		return Qnil;
	const egfx_host_api_t *api =
		(const egfx_host_api_t *) env->get_user_ptr(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!api || api->abi_version != EGFX_ABI_VERSION
	    || api->struct_size < sizeof(egfx_host_api_t)
	    || !api->register_provider)
		return Qnil;
	bool ok = api->register_provider(&g_etaf_mpv_vtable);
	return etaf_intern(env, ok ? "t" : "nil");
#else
	(void) args;
	return etaf_intern(env, "nil");
#endif
}

static emacs_value
f_create_egfx (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
#ifdef ETAF_HAS_EGFX_ABI
	if (!etaf_mpv_ensure_loaded(NULL))
		return Qnil;

#if defined(__APPLE__) || defined(_WIN32)
	const char *default_hwdec = "auto-safe";
#else
	const char *default_hwdec = "auto-copy";
#endif
	mpv_handle *mpv = etaf_mpv_init_handle(env, nargs, args, default_hwdec);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!mpv)
		return Qnil;

	etaf_mpv_ctx *ctx = calloc(1, sizeof *ctx);
	if (!ctx) {
		g_mpv.terminate_destroy(mpv);
		return Qnil;
	}
	if (!etaf_mpv_ctx_init_sync(ctx)) {
		free(ctx);
		g_mpv.terminate_destroy(mpv);
		return Qnil;
	}
	ctx->mpv = mpv;
	atomic_init(&ctx->needs_render, 0);
	atomic_init(&ctx->destroyed, 0);
	atomic_init(&ctx->mpv_refs, 1);
	atomic_init(&ctx->struct_refs, 1);
	atomic_init(&ctx->async_active, 0);
	atomic_init(&ctx->async_worker_cleanup, 0);

	uint64_t token = etaf_mpv_pending_insert(ctx);
	if (token == 0) {
		etaf_mpv_teardown(ctx);
		etaf_mpv_drop_struct_ref(ctx);
		return Qnil;
	}
	char tok_buf[32];
	snprintf(tok_buf, sizeof tok_buf, "%llu", (unsigned long long) token);
	emacs_value ptr = env->make_user_ptr(env, etaf_mpv_finalize, ctx);
	if (etaf_env_exit_p(env)) {
		etaf_mpv_teardown(ctx);
		etaf_mpv_drop_struct_ref(ctx);
		return NULL;
	}
	emacs_value tok_str = etaf_make_str(env, tok_buf);
	ETAF_RET_ON_EXIT(env, NULL);
	return etaf_cons(env, ptr, tok_str);
#else
	(void) nargs; (void) args;
	return Qnil;
#endif
}

static emacs_value
f_destroy (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	etaf_mpv_ctx *ctx = (etaf_mpv_ctx *) env->get_user_ptr(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (ctx)
		etaf_mpv_teardown(ctx);
	return etaf_intern(env, "t");
}

static emacs_value
f_command (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx)
		return etaf_make_err_pair(env, -3, "uninitialized");

	emacs_value Flength = etaf_intern(env, "length");
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value Fcar = etaf_intern(env, "car");
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value Fcdr = etaf_intern(env, "cdr");
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value list = args[1];
	emacs_value len_val = env->funcall(env, Flength, 1, &list);
	ETAF_RET_ON_EXIT(env, NULL);
	intmax_t len = env->extract_integer(env, len_val);
	ETAF_RET_ON_EXIT(env, NULL);
	if (len <= 0 || len > 64)
		return etaf_make_err_pair(env, -4, "invalid command length");

	char **cargs = calloc((size_t) len + 1, sizeof(char *));
	if (!cargs)
		return etaf_make_err_pair(env, -2, "out of memory");

	emacs_value cur = list;
	for (intmax_t i = 0; i < len; i++) {
		emacs_value item = env->funcall(env, Fcar, 1, &cur);
		if (etaf_env_exit_p(env)) {
			for (intmax_t j = 0; j < i; j++)
				free(cargs[j]);
			free(cargs);
			return NULL;
		}
		cur = env->funcall(env, Fcdr, 1, &cur);
		if (etaf_env_exit_p(env)) {
			for (intmax_t j = 0; j < i; j++)
				free(cargs[j]);
			free(cargs);
			return NULL;
		}
		cargs[i] = etaf_copy_lisp_string(env, item);
		if (!cargs[i]) {
			for (intmax_t j = 0; j < i; j++)
				free(cargs[j]);
			free(cargs);
			ETAF_RET_ON_EXIT(env, NULL);
			return etaf_make_err_pair(env, -4, "command args must be strings");
		}
	}

	int rc = g_mpv.command(ctx->mpv, (const char **) cargs);
	for (intmax_t i = 0; i < len; i++)
		free(cargs[i]);
	free(cargs);

	if (rc >= 0)
		return env->make_integer(env, 0);
	return etaf_make_err_pair(env, rc, g_mpv.error_string(rc));
}

static emacs_value
f_set_property (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx)
		return Qnil;
	char *name = etaf_copy_lisp_string(env, args[1]);
	if (!name)
		return etaf_env_exit_p(env) ? NULL : Qnil;

	emacs_value val = args[2];
	emacs_value type = env->type_of(env, val);
	ETAF_GOTO_ON_EXIT(env, fail_exit);
	bool val_not_nil = env->is_not_nil(env, val);
	ETAF_GOTO_ON_EXIT(env, fail_exit);
	emacs_value Qt = etaf_intern(env, "t");
	ETAF_GOTO_ON_EXIT(env, fail_exit);
	emacs_value Qinteger = etaf_intern(env, "integer");
	ETAF_GOTO_ON_EXIT(env, fail_exit);
	emacs_value Qfloat = etaf_intern(env, "float");
	ETAF_GOTO_ON_EXIT(env, fail_exit);

	int rc;
	if (!val_not_nil) {
		int flag = 0;
		rc = g_mpv.set_property(ctx->mpv, name, ETAF_MPV_FORMAT_FLAG, &flag);
	} else if (env->eq(env, val, Qt)) {
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		int flag = 1;
		rc = g_mpv.set_property(ctx->mpv, name, ETAF_MPV_FORMAT_FLAG, &flag);
	} else if (env->eq(env, type, Qinteger)) {
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		int64_t n = (int64_t) env->extract_integer(env, val);
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		rc = g_mpv.set_property(ctx->mpv, name, ETAF_MPV_FORMAT_INT64, &n);
	} else if (env->eq(env, type, Qfloat)) {
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		double d = env->extract_float(env, val);
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		rc = g_mpv.set_property(ctx->mpv, name, ETAF_MPV_FORMAT_DOUBLE, &d);
	} else {
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		char *s = etaf_copy_lisp_string(env, val);
		if (!s) {
			free(name);
			return etaf_env_exit_p(env) ? NULL : Qnil;
		}
		rc = g_mpv.set_property_string(ctx->mpv, name, s);
		free(s);
	}
	free(name);
	if (rc >= 0)
		return Qt;
	return etaf_make_err_pair(env, rc, g_mpv.error_string(rc));

fail_exit:
	free(name);
	return NULL;
}

static emacs_value
f_get_property (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx)
		return Qnil;
	char *name = etaf_copy_lisp_string(env, args[1]);
	if (!name)
		return etaf_env_exit_p(env) ? NULL : Qnil;

	emacs_value kind = NULL;
	if (nargs >= 3) {
		bool has_kind = env->is_not_nil(env, args[2]);
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		if (has_kind)
			kind = args[2];
	}
	if (!kind) {
		kind = etaf_intern(env, "node");
		ETAF_GOTO_ON_EXIT(env, fail_exit);
	}

	emacs_value Qstring = etaf_intern(env, "string");
	ETAF_GOTO_ON_EXIT(env, fail_exit);
	emacs_value Qbool = etaf_intern(env, "bool");
	ETAF_GOTO_ON_EXIT(env, fail_exit);
	emacs_value Qint = etaf_intern(env, "int");
	ETAF_GOTO_ON_EXIT(env, fail_exit);
	emacs_value Qfloat = etaf_intern(env, "float");
	ETAF_GOTO_ON_EXIT(env, fail_exit);
	emacs_value out = Qnil;

	if (env->eq(env, kind, Qstring)) {
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		char *s = g_mpv.get_property_string(ctx->mpv, name);
		if (s) {
			out = etaf_make_str(env, s);
			g_mpv.free_fn(s);
			ETAF_GOTO_ON_EXIT(env, fail_exit);
		}
	} else if (env->eq(env, kind, Qbool)) {
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		int flag = 0;
		if (g_mpv.get_property(ctx->mpv, name, ETAF_MPV_FORMAT_FLAG, &flag) >= 0) {
			out = etaf_intern(env, flag ? "t" : "nil");
			ETAF_GOTO_ON_EXIT(env, fail_exit);
		}
	} else if (env->eq(env, kind, Qint)) {
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		int64_t n = 0;
		if (g_mpv.get_property(ctx->mpv, name, ETAF_MPV_FORMAT_INT64, &n) >= 0) {
			out = env->make_integer(env, (intmax_t) n);
			ETAF_GOTO_ON_EXIT(env, fail_exit);
		}
	} else if (env->eq(env, kind, Qfloat)) {
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		double d = 0.0;
		if (g_mpv.get_property(ctx->mpv, name, ETAF_MPV_FORMAT_DOUBLE, &d) >= 0) {
			out = env->make_float(env, d);
			ETAF_GOTO_ON_EXIT(env, fail_exit);
		}
	} else {
		ETAF_GOTO_ON_EXIT(env, fail_exit);
		etaf_mpv_node node;
		memset(&node, 0, sizeof node);
		if (g_mpv.get_property(ctx->mpv, name, ETAF_MPV_FORMAT_NODE, &node) >= 0) {
			out = etaf_mpv_node_to_lisp(env, &node);
			g_mpv.free_node_contents(&node);
			ETAF_GOTO_ON_EXIT(env, fail_exit);
		}
	}
	free(name);
	return out;

fail_exit:
	free(name);
	return NULL;
}

static emacs_value
f_poll_events (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx)
		return Qnil;

	emacs_value Flist = etaf_intern(env, "list");
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value Kevent = etaf_intern(env, ":event");
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value acc = Qnil;
	for (int guard = 0; guard < 128; guard++) {
		etaf_mpv_event *ev = g_mpv.wait_event(ctx->mpv, 0.0);
		if (!ev || ev->event_id == ETAF_MPV_EVENT_NONE)
			break;
		emacs_value entry = Qnil;
		switch (ev->event_id) {
		case ETAF_MPV_EVENT_START_FILE: {
			emacs_value sym = etaf_intern(env, "start-file");
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value a[2] = { Kevent, sym };
			entry = env->funcall(env, Flist, 2, a);
			ETAF_RET_ON_EXIT(env, NULL);
			break;
		}
		case ETAF_MPV_EVENT_FILE_LOADED: {
			emacs_value sym = etaf_intern(env, "file-loaded");
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value a[2] = { Kevent, sym };
			entry = env->funcall(env, Flist, 2, a);
			ETAF_RET_ON_EXIT(env, NULL);
			break;
		}
		case ETAF_MPV_EVENT_VIDEO_RECONFIG: {
			emacs_value sym = etaf_intern(env, "video-reconfig");
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value a[2] = { Kevent, sym };
			entry = env->funcall(env, Flist, 2, a);
			ETAF_RET_ON_EXIT(env, NULL);
			break;
		}
		case ETAF_MPV_EVENT_SEEK: {
			emacs_value sym = etaf_intern(env, "seek");
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value a[2] = { Kevent, sym };
			entry = env->funcall(env, Flist, 2, a);
			ETAF_RET_ON_EXIT(env, NULL);
			break;
		}
		case ETAF_MPV_EVENT_PLAYBACK_RESTART: {
			emacs_value sym = etaf_intern(env, "playback-restart");
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value a[2] = { Kevent, sym };
			entry = env->funcall(env, Flist, 2, a);
			ETAF_RET_ON_EXIT(env, NULL);
			break;
		}
		case ETAF_MPV_EVENT_END_FILE: {
			etaf_mpv_event_end_file *ef = (etaf_mpv_event_end_file *) ev->data;
			const char *reason = "other";
			emacs_value err_val = Qnil;
			if (ef) {
				switch (ef->reason) {
				case ETAF_MPV_END_EOF: reason = "eof"; break;
				case ETAF_MPV_END_STOP: reason = "stop"; break;
				case ETAF_MPV_END_QUIT: reason = "quit"; break;
				case ETAF_MPV_END_ERROR:
					reason = "error";
					if (ef->error < 0) {
						err_val = etaf_make_str(
							env, g_mpv.error_string(ef->error));
						ETAF_RET_ON_EXIT(env, NULL);
					}
					break;
				case ETAF_MPV_END_REDIRECT: reason = "redirect"; break;
				}
			}
			emacs_value sym_end = etaf_intern(env, "end-file");
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value k_reason = etaf_intern(env, ":reason");
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value sym_reason = etaf_intern(env, reason);
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value k_error = etaf_intern(env, ":error");
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value a[6] = {
				Kevent, sym_end,
				k_reason, sym_reason,
				k_error, err_val
			};
			entry = env->funcall(env, Flist, 6, a);
			ETAF_RET_ON_EXIT(env, NULL);
			break;
		}
		case ETAF_MPV_EVENT_SHUTDOWN: {
			emacs_value sym = etaf_intern(env, "shutdown");
			ETAF_RET_ON_EXIT(env, NULL);
			emacs_value a[2] = { Kevent, sym };
			entry = env->funcall(env, Flist, 2, a);
			ETAF_RET_ON_EXIT(env, NULL);
			break;
		}
		default:
			break;
		}
		bool has_entry = env->is_not_nil(env, entry);
		ETAF_RET_ON_EXIT(env, NULL);
		if (has_entry) {
			acc = etaf_cons(env, entry, acc);
			ETAF_RET_ON_EXIT(env, NULL);
		}
	}
	emacs_value Fnreverse = etaf_intern(env, "nreverse");
	ETAF_RET_ON_EXIT(env, NULL);
	return env->funcall(env, Fnreverse, 1, &acc);
}

static emacs_value
f_frame_ready_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx || !ctx->render)
		return Qnil;
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire))
		return Qnil;
	bool ready = false;
	etaf_sw_lock(ctx);
	if (!atomic_load_explicit(&ctx->async_active, memory_order_acquire)
	    && !atomic_load_explicit(&ctx->destroyed, memory_order_acquire)
	    && ctx->render) {
		if (atomic_exchange_explicit(&ctx->needs_render, 0, memory_order_acq_rel)) {
			uint64_t flags = g_mpv.render_context_update(ctx->render);
			if (flags & ETAF_MPV_RENDER_UPDATE_FRAME)
				ready = true;
		}
	}
	etaf_sw_unlock(ctx);
	return ready ? etaf_intern(env, "t") : Qnil;
}

static bool
etaf_mpv_render_sw (etaf_mpv_ctx *ctx, int width, int height,
                    const char *fmt, size_t *out_stride)
{
	size_t stride = (((size_t) width * 4u) + 63u) & ~(size_t) 63u;
	size_t need = stride * (size_t) height;
	if (!etaf_mpv_ensure_sw_buf(ctx, need))
		return false;

	int size[2] = { width, height };
	int block = 0;
	etaf_mpv_render_param params[] = {
		{ ETAF_MPV_RP_SW_SIZE, size },
		{ ETAF_MPV_RP_SW_FORMAT, (void *) fmt },
		{ ETAF_MPV_RP_SW_STRIDE, &stride },
		{ ETAF_MPV_RP_SW_POINTER, ctx->sw_buf },
		{ ETAF_MPV_RP_BLOCK_FOR_TARGET_TIME, &block },
		{ ETAF_MPV_RP_INVALID, NULL }
	};
	int rc = g_mpv.render_context_render(ctx->render, params);
	if (rc < 0)
		return false;
	g_mpv.render_context_report_swap(ctx->render);
	*out_stride = stride;
	return true;
}

static emacs_value
f_render_ppm (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx || !ctx->render)
		return Qnil;
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire))
		return Qnil;
	intmax_t req_w = env->extract_integer(env, args[1]);
	ETAF_RET_ON_EXIT(env, NULL);
	intmax_t req_h = env->extract_integer(env, args[2]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (req_w <= 0 || req_h <= 0 || req_w > 8192 || req_h > 8192)
		return Qnil;
	int width = (int) req_w;
	int height = (int) req_h;

	etaf_sw_lock(ctx);
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire)
	    || atomic_load_explicit(&ctx->destroyed, memory_order_acquire)
	    || !ctx->render) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}
	size_t stride = 0;
	if (!etaf_mpv_render_sw(ctx, width, height, "rgb0", &stride)) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}

	char header[48];
	int hlen = snprintf(header, sizeof header, "P6\n%d %d\n255\n", width, height);
	if (hlen <= 0) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}

	size_t total = (size_t) hlen + (size_t) width * (size_t) height * 3u;
	if (!etaf_mpv_ensure_out_buf(ctx, total)) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}

	memcpy(ctx->out_buf, header, (size_t) hlen);
	uint8_t *dst = ctx->out_buf + hlen;
	for (int y = 0; y < height; y++) {
		const uint8_t *src = ctx->sw_buf + (size_t) y * stride;
		for (int x = 0; x < width; x++) {
			dst[0] = src[0];
			dst[1] = src[1];
			dst[2] = src[2];
			dst += 3;
			src += 4;
		}
	}
	emacs_value out = env->make_unibyte_string(env, (const char *) ctx->out_buf,
	                                           (ptrdiff_t) total);
	etaf_sw_unlock(ctx);
	return etaf_env_exit_p(env) ? NULL : out;
}

static inline void
etaf_put_u16_le (uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t) (v & 0xffu);
	p[1] = (uint8_t) ((v >> 8) & 0xffu);
}

static inline void
etaf_put_u32_le (uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t) (v & 0xffu);
	p[1] = (uint8_t) ((v >> 8) & 0xffu);
	p[2] = (uint8_t) ((v >> 16) & 0xffu);
	p[3] = (uint8_t) ((v >> 24) & 0xffu);
}

static inline void
etaf_put_tiff_entry (uint8_t *p, uint16_t tag, uint16_t type,
                     uint32_t count, uint32_t value)
{
	etaf_put_u16_le(p + 0, tag);
	etaf_put_u16_le(p + 2, type);
	etaf_put_u32_le(p + 4, count);
	etaf_put_u32_le(p + 8, value);
}

static bool
etaf_mpv_pack_rgb24_tiff (etaf_mpv_ctx *ctx, const uint8_t *src_rgba,
                          size_t stride, int width, int height,
                          size_t *out_total)
{
	/* Minimal uncompressed 24-bit RGB Baseline TIFF (128-byte header).
	   Emacs's native TIFF/ImageIO loader decodes this ~4.5x faster than
	   P6 PPM while staying 100% lossless.  */
	const size_t data_off = 128u;
	size_t img_bytes = (size_t) width * (size_t) height * 3u;
	size_t total = data_off + img_bytes;
	if (!etaf_mpv_ensure_out_buf(ctx, total))
		return false;

	uint8_t *hdr = ctx->out_buf;
	memset(hdr, 0, data_off);
	hdr[0] = 'I';
	hdr[1] = 'I';
	etaf_put_u16_le(hdr + 2, 42u);
	etaf_put_u32_le(hdr + 4, 8u);   /* IFD offset */
	etaf_put_u16_le(hdr + 8, 9u);   /* 9 directory entries */
	uint8_t *e = hdr + 10;
	etaf_put_tiff_entry(e + 0 * 12, 256u, 4u, 1u, (uint32_t) width);     /* ImageWidth */
	etaf_put_tiff_entry(e + 1 * 12, 257u, 4u, 1u, (uint32_t) height);    /* ImageLength */
	etaf_put_tiff_entry(e + 2 * 12, 258u, 3u, 3u, 122u);                 /* BitsPerSample -> [8,8,8] */
	etaf_put_tiff_entry(e + 3 * 12, 259u, 3u, 1u, 1u);                   /* Compression = None */
	etaf_put_tiff_entry(e + 4 * 12, 262u, 3u, 1u, 2u);                   /* Photometric = RGB */
	etaf_put_tiff_entry(e + 5 * 12, 273u, 4u, 1u, (uint32_t) data_off);  /* StripOffsets */
	etaf_put_tiff_entry(e + 6 * 12, 277u, 3u, 1u, 3u);                   /* SamplesPerPixel = 3 */
	etaf_put_tiff_entry(e + 7 * 12, 278u, 4u, 1u, (uint32_t) height);    /* RowsPerStrip */
	etaf_put_tiff_entry(e + 8 * 12, 279u, 4u, 1u, (uint32_t) img_bytes); /* StripByteCounts */
	etaf_put_u32_le(hdr + 118, 0u); /* Next IFD = 0 */
	etaf_put_u16_le(hdr + 122, 8u);
	etaf_put_u16_le(hdr + 124, 8u);
	etaf_put_u16_le(hdr + 126, 8u);

	uint8_t *dst = ctx->out_buf + data_off;
	for (int y = 0; y < height; y++) {
		const uint8_t *src = src_rgba + (size_t) y * stride;
		int x = 0;
		for (; x + 4 <= width; x += 4) {
			dst[0]  = src[0];  dst[1]  = src[1];  dst[2]  = src[2];
			dst[3]  = src[4];  dst[4]  = src[5];  dst[5]  = src[6];
			dst[6]  = src[8];  dst[7]  = src[9];  dst[8]  = src[10];
			dst[9]  = src[12]; dst[10] = src[13]; dst[11] = src[14];
			dst += 12;
			src += 16;
		}
		for (; x < width; x++) {
			dst[0] = src[0];
			dst[1] = src[1];
			dst[2] = src[2];
			dst += 3;
			src += 4;
		}
	}
	*out_total = total;
	return true;
}

static bool
etaf_mpv_encode_tiff (etaf_mpv_ctx *ctx, int width, int height, size_t *out_total)
{
	size_t stride = 0;
	if (!etaf_mpv_render_sw(ctx, width, height, "rgb0", &stride))
		return false;
	return etaf_mpv_pack_rgb24_tiff(ctx, ctx->sw_buf, stride, width, height, out_total);
}

static emacs_value
f_render_tiff (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx || !ctx->render)
		return Qnil;
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire))
		return Qnil;
	intmax_t req_w = env->extract_integer(env, args[1]);
	ETAF_RET_ON_EXIT(env, NULL);
	intmax_t req_h = env->extract_integer(env, args[2]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (req_w <= 0 || req_h <= 0 || req_w > 8192 || req_h > 8192)
		return Qnil;
	int width = (int) req_w;
	int height = (int) req_h;

	etaf_sw_lock(ctx);
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire)
	    || atomic_load_explicit(&ctx->destroyed, memory_order_acquire)
	    || !ctx->render) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}
	size_t total = 0;
	if (!etaf_mpv_encode_tiff(ctx, width, height, &total)) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}
	emacs_value out = env->make_unibyte_string(env, (const char *) ctx->out_buf,
	                                           (ptrdiff_t) total);
	etaf_sw_unlock(ctx);
	return etaf_env_exit_p(env) ? NULL : out;
}

static bool
etaf_mpv_write_all_file (const char *path, const uint8_t *buf, size_t len)
{
#ifdef _WIN32
	FILE *fp = fopen(path, "wb");
	if (!fp)
		return false;
	size_t written = fwrite(buf, 1, len, fp);
	int rc = fclose(fp);
	return written == len && rc == 0;
#else
	int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
	if (fd < 0)
		return false;
	size_t off = 0;
	while (off < len) {
		ssize_t n = write(fd, buf + off, len - off);
		if (n > 0) {
			off += (size_t) n;
			continue;
		}
		if (n < 0 && errno == EINTR)
			continue;
		close(fd);
		return false;
	}
	return close(fd) == 0;
#endif
}

static emacs_value
f_render_tiff_file (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx || !ctx->render)
		return Qnil;
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire))
		return Qnil;
	char *path = etaf_copy_lisp_string(env, args[1]);
	if (etaf_env_exit_p(env)) {
		free(path);
		return NULL;
	}
	intmax_t req_w = env->extract_integer(env, args[2]);
	if (etaf_env_exit_p(env)) {
		free(path);
		return NULL;
	}
	intmax_t req_h = env->extract_integer(env, args[3]);
	if (etaf_env_exit_p(env)) {
		free(path);
		return NULL;
	}
	if (!path || req_w <= 0 || req_h <= 0 || req_w > 8192 || req_h > 8192) {
		free(path);
		return Qnil;
	}
	int width = (int) req_w;
	int height = (int) req_h;
	bool ok = false;
	etaf_sw_lock(ctx);
	if (!atomic_load_explicit(&ctx->async_active, memory_order_acquire)
	    && !atomic_load_explicit(&ctx->destroyed, memory_order_acquire)
	    && ctx->render) {
		size_t total = 0;
		ok = etaf_mpv_encode_tiff(ctx, width, height, &total)
			&& etaf_mpv_write_all_file(path, ctx->out_buf, total);
	}
	etaf_sw_unlock(ctx);
	free(path);
	return ok ? etaf_intern(env, "t") : Qnil;
}

static int64_t
etaf_monotonic_ns (void)
{
#ifdef _WIN32
	LARGE_INTEGER freq, now;
	QueryPerformanceFrequency(&freq);
	QueryPerformanceCounter(&now);
	if (freq.QuadPart <= 0)
		return 0;
	return (int64_t) (((double) now.QuadPart * 1000000000.0) / (double) freq.QuadPart);
#else
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t) ts.tv_sec * 1000000000LL + (int64_t) ts.tv_nsec;
#endif
}

static void
etaf_mpv_render_worker_body (etaf_mpv_ctx *ctx)
{
	for (;;) {
		etaf_mu_lock(ctx);
		while (!ctx->async_stop && !ctx->async_dirty && !ctx->async_force) {
#ifdef _WIN32
			SleepConditionVariableCS(&ctx->render_cv, &ctx->render_mu, INFINITE);
#else
			pthread_cond_wait(&ctx->render_cv, &ctx->render_mu);
#endif
		}
		if (ctx->async_stop) {
			etaf_mu_unlock(ctx);
			break;
		}
		if (!ctx->async_force && ctx->async_min_interval_ns > 0
		    && ctx->async_last_render_ns > 0) {
			int64_t now_ns = etaf_monotonic_ns();
			int64_t rem_ns = (ctx->async_last_render_ns + ctx->async_min_interval_ns) - now_ns;
			if (rem_ns > 1000000LL) {
				if (rem_ns > 100000000LL)
					rem_ns = 100000000LL;
#ifdef _WIN32
				DWORD ms = (DWORD) ((rem_ns + 999999LL) / 1000000LL);
				if (ms == 0) ms = 1;
				SleepConditionVariableCS(&ctx->render_cv, &ctx->render_mu, ms);
#elif defined(__APPLE__)
				struct timespec rel;
				rel.tv_sec = (time_t) (rem_ns / 1000000000LL);
				rel.tv_nsec = (long) (rem_ns % 1000000000LL);
				pthread_cond_timedwait_relative_np(&ctx->render_cv, &ctx->render_mu, &rel);
#else
				struct timespec until;
				clockid_t clk = ctx->cond_monotonic ? CLOCK_MONOTONIC : CLOCK_REALTIME;
				clock_gettime(clk, &until);
				until.tv_sec += (time_t) (rem_ns / 1000000000LL);
				until.tv_nsec += (long) (rem_ns % 1000000000LL);
				if (until.tv_nsec >= 1000000000L) {
					until.tv_sec += 1;
					until.tv_nsec -= 1000000000L;
				}
				pthread_cond_timedwait(&ctx->render_cv, &ctx->render_mu, &until);
#endif
				if (ctx->async_stop) {
					etaf_mu_unlock(ctx);
					break;
				}
			}
		}
		int force = ctx->async_force;
		ctx->async_dirty = 0;
		ctx->async_force = 0;
		int w = ctx->async_w;
		int h = ctx->async_h;
		int pinned_a = ctx->async_pinned_a;
		int pinned_b = ctx->async_pinned_b;
		int ready = ctx->async_ready_slot;
		int slot = ctx->async_write_slot;
		for (int tries = 0; tries < ETAF_MPV_RING_SLOTS; tries++) {
			if (slot != pinned_a && slot != pinned_b && slot != ready)
				break;
			slot = (slot + 1) % ETAF_MPV_RING_SLOTS;
		}
		ctx->async_write_slot = (slot + 1) % ETAF_MPV_RING_SLOTS;
		etaf_mu_unlock(ctx);

		bool rendered = false;
		int64_t start_ns = 0;
		etaf_sw_lock(ctx);
		if (ctx->render) {
			uint64_t flags = g_mpv.render_context_update(ctx->render);
			if ((flags & ETAF_MPV_RENDER_UPDATE_FRAME) || force) {
				start_ns = etaf_monotonic_ns();
				char path[560];
				snprintf(path, sizeof path, "%s-%d.tif", ctx->async_prefix, slot);
				size_t total = 0;
				if (etaf_mpv_encode_tiff(ctx, w, h, &total)
				    && etaf_mpv_write_all_file(path, ctx->out_buf, total)) {
					rendered = true;
				}
			}
		}
		etaf_sw_unlock(ctx);

		if (rendered) {
			etaf_mu_lock(ctx);
			ctx->async_ready_slot = slot;
			ctx->async_ready_seq++;
			ctx->async_last_render_ns = start_ns;
			etaf_mu_unlock(ctx);
		}
	}
	if (atomic_load_explicit(&ctx->async_worker_cleanup, memory_order_acquire))
		etaf_mpv_unlink_ring_files(ctx->async_prefix);
	etaf_mpv_drop_mpv_ref(ctx);
	etaf_mpv_drop_struct_ref(ctx);
}

#ifdef _WIN32
static DWORD WINAPI
etaf_mpv_render_worker_win32 (LPVOID arg)
{
	etaf_mpv_render_worker_body((etaf_mpv_ctx *) arg);
	return 0;
}
#else
static void *
etaf_mpv_render_worker (void *arg)
{
	etaf_mpv_render_worker_body((etaf_mpv_ctx *) arg);
	return NULL;
}
#endif

static emacs_value
f_async_start (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx || !ctx->render || !ctx->sync_inited)
		return Qnil;
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire))
		return etaf_intern(env, "t");
	char *prefix = etaf_copy_lisp_string(env, args[1]);
	if (etaf_env_exit_p(env)) {
		free(prefix);
		return NULL;
	}
	intmax_t req_w = env->extract_integer(env, args[2]);
	if (etaf_env_exit_p(env)) {
		free(prefix);
		return NULL;
	}
	intmax_t req_h = env->extract_integer(env, args[3]);
	if (etaf_env_exit_p(env)) {
		free(prefix);
		return NULL;
	}
	intmax_t req_fps = 0;
	if (nargs >= 5) {
		bool has_fps = env->is_not_nil(env, args[4]);
		if (etaf_env_exit_p(env)) {
			free(prefix);
			return NULL;
		}
		if (has_fps) {
			req_fps = env->extract_integer(env, args[4]);
			if (etaf_env_exit_p(env)) {
				free(prefix);
				return NULL;
			}
		}
	}
	if (!prefix || strlen(prefix) >= sizeof ctx->async_prefix - 16
	    || req_w <= 0 || req_h <= 0 || req_w > 8192 || req_h > 8192) {
		free(prefix);
		return Qnil;
	}
	int width = (int) req_w;
	int height = (int) req_h;
	int max_fps = (req_fps > 0 && req_fps <= 120) ? (int) req_fps : 0;

	etaf_sw_lock(ctx);
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire)) {
		etaf_sw_unlock(ctx);
		free(prefix);
		return etaf_intern(env, "t");
	}
	etaf_mu_lock(ctx);
	snprintf(ctx->async_prefix, sizeof ctx->async_prefix, "%s", prefix);
	free(prefix);
	ctx->async_stop = 0;
	ctx->async_dirty = atomic_exchange_explicit(&ctx->needs_render, 0, memory_order_acq_rel) ? 1 : 0;
	ctx->async_force = 0;
	ctx->async_w = width;
	ctx->async_h = height;
	ctx->async_write_slot = 0;
	ctx->async_ready_slot = -1;
	ctx->async_ready_seq = 0;
	ctx->async_taken_seq = 0;
	ctx->async_pinned_a = -1;
	ctx->async_pinned_b = -1;
	ctx->async_min_interval_ns = (max_fps > 0 && max_fps <= 120)
		? (1000000000LL / (int64_t) max_fps) : 0;
	ctx->async_last_render_ns = 0;
	atomic_store_explicit(&ctx->async_worker_cleanup, 0, memory_order_release);
	atomic_store_explicit(&ctx->async_active, 1, memory_order_release);
	etaf_mu_unlock(ctx);
	atomic_fetch_add_explicit(&ctx->mpv_refs, 1, memory_order_relaxed);
	atomic_fetch_add_explicit(&ctx->struct_refs, 1, memory_order_relaxed);
#ifdef _WIN32
	ctx->render_thread = CreateThread(NULL, 0, etaf_mpv_render_worker_win32, ctx, 0, NULL);
	if (!ctx->render_thread) {
		atomic_store_explicit(&ctx->async_active, 0, memory_order_release);
		etaf_sw_unlock(ctx);
		etaf_mpv_drop_mpv_ref(ctx);
		etaf_mpv_drop_struct_ref(ctx);
		return Qnil;
	}
#else
	if (pthread_create(&ctx->render_thread, NULL, etaf_mpv_render_worker, ctx) != 0) {
		atomic_store_explicit(&ctx->async_active, 0, memory_order_release);
		etaf_sw_unlock(ctx);
		etaf_mpv_drop_mpv_ref(ctx);
		etaf_mpv_drop_struct_ref(ctx);
		return Qnil;
	}
#endif
	etaf_sw_unlock(ctx);
	return etaf_intern(env, "t");
}

static emacs_value
f_async_resize (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx || !atomic_load_explicit(&ctx->async_active, memory_order_acquire))
		return Qnil;
	intmax_t req_w = env->extract_integer(env, args[1]);
	ETAF_RET_ON_EXIT(env, NULL);
	intmax_t req_h = env->extract_integer(env, args[2]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (req_w <= 0 || req_h <= 0 || req_w > 8192 || req_h > 8192)
		return Qnil;
	int width = (int) req_w;
	int height = (int) req_h;
	etaf_mu_lock(ctx);
	ctx->async_w = width;
	ctx->async_h = height;
	ctx->async_force = 1;
	etaf_cv_signal(ctx);
	etaf_mu_unlock(ctx);
	return etaf_intern(env, "t");
}

static emacs_value
f_async_take (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx || !atomic_load_explicit(&ctx->async_active, memory_order_acquire))
		return Qnil;
	int slot = -1;
	uint64_t seq = 0;
	etaf_mu_lock(ctx);
	if (ctx->async_ready_slot >= 0 && ctx->async_ready_seq > ctx->async_taken_seq) {
		slot = ctx->async_ready_slot;
		seq = ctx->async_ready_seq;
		ctx->async_taken_seq = seq;
		if (slot != ctx->async_pinned_a) {
			ctx->async_pinned_b = ctx->async_pinned_a;
			ctx->async_pinned_a = slot;
		}
	}
	etaf_mu_unlock(ctx);
	if (slot < 0)
		return Qnil;
	char path[560];
	snprintf(path, sizeof path, "%s-%d.tif", ctx->async_prefix, slot);
	emacs_value Flist = etaf_intern(env, "list");
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value v_slot = env->make_integer(env, (intmax_t) slot);
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value v_path = etaf_make_str(env, path);
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value v_seq = env->make_integer(env, (intmax_t) seq);
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value out[3] = { v_slot, v_path, v_seq };
	return env->funcall(env, Flist, 3, out);
}

#ifdef ETAF_EMACS_HAS_CANVAS
static bool
etaf_canvas_get_dims (emacs_env *env, emacs_value canvas, int *out_w, int *out_h)
{
#  ifdef ETAF_EMACS_HAS_CANVAS_DIMS
	intmax_t cw = env->canvas_width(env, canvas);
	ETAF_RET_ON_EXIT(env, false);
	intmax_t ch = env->canvas_height(env, canvas);
	ETAF_RET_ON_EXIT(env, false);
	if (cw <= 0 || ch <= 0 || cw > 8192 || ch > 8192)
		return false;
	*out_w = (int) cw;
	*out_h = (int) ch;
	return true;
#  else
	emacs_value Ffboundp = etaf_intern(env, "fboundp");
	ETAF_RET_ON_EXIT(env, false);
	emacs_value Fcw = etaf_intern(env, "canvas-width");
	ETAF_RET_ON_EXIT(env, false);
	emacs_value Fch = etaf_intern(env, "canvas-height");
	ETAF_RET_ON_EXIT(env, false);
	emacs_value v_has_cw = env->funcall(env, Ffboundp, 1, &Fcw);
	ETAF_RET_ON_EXIT(env, false);
	bool has_cw = env->is_not_nil(env, v_has_cw);
	ETAF_RET_ON_EXIT(env, false);
	emacs_value v_has_ch = env->funcall(env, Ffboundp, 1, &Fch);
	ETAF_RET_ON_EXIT(env, false);
	bool has_ch = env->is_not_nil(env, v_has_ch);
	ETAF_RET_ON_EXIT(env, false);
	if (has_cw && has_ch) {
		emacs_value vw = env->funcall(env, Fcw, 1, &canvas);
		ETAF_RET_ON_EXIT(env, false);
		emacs_value vh = env->funcall(env, Fch, 1, &canvas);
		ETAF_RET_ON_EXIT(env, false);
		intmax_t cw = env->extract_integer(env, vw);
		ETAF_RET_ON_EXIT(env, false);
		intmax_t ch = env->extract_integer(env, vh);
		ETAF_RET_ON_EXIT(env, false);
		if (cw <= 0 || ch <= 0 || cw > 8192 || ch > 8192)
			return false;
		*out_w = (int) cw;
		*out_h = (int) ch;
		return true;
	}
	emacs_value Fcs = etaf_intern(env, "canvas-size");
	ETAF_RET_ON_EXIT(env, false);
	emacs_value v_has_cs = env->funcall(env, Ffboundp, 1, &Fcs);
	ETAF_RET_ON_EXIT(env, false);
	bool has_cs = env->is_not_nil(env, v_has_cs);
	ETAF_RET_ON_EXIT(env, false);
	if (has_cs) {
		emacs_value sz = env->funcall(env, Fcs, 1, &canvas);
		ETAF_RET_ON_EXIT(env, false);
		emacs_value Fconsp = etaf_intern(env, "consp");
		ETAF_RET_ON_EXIT(env, false);
		emacs_value v_is_cons = env->funcall(env, Fconsp, 1, &sz);
		ETAF_RET_ON_EXIT(env, false);
		if (env->is_not_nil(env, v_is_cons)) {
			ETAF_RET_ON_EXIT(env, false);
			emacs_value Fcar = etaf_intern(env, "car");
			ETAF_RET_ON_EXIT(env, false);
			emacs_value Fcdr = etaf_intern(env, "cdr");
			ETAF_RET_ON_EXIT(env, false);
			emacs_value vw = env->funcall(env, Fcar, 1, &sz);
			ETAF_RET_ON_EXIT(env, false);
			emacs_value tail = env->funcall(env, Fcdr, 1, &sz);
			ETAF_RET_ON_EXIT(env, false);
			emacs_value v_tail_cons = env->funcall(env, Fconsp, 1, &tail);
			ETAF_RET_ON_EXIT(env, false);
			emacs_value vh = env->is_not_nil(env, v_tail_cons)
				? env->funcall(env, Fcar, 1, &tail)
				: tail;
			ETAF_RET_ON_EXIT(env, false);
			intmax_t cw = env->extract_integer(env, vw);
			ETAF_RET_ON_EXIT(env, false);
			intmax_t ch = env->extract_integer(env, vh);
			ETAF_RET_ON_EXIT(env, false);
			if (cw <= 0 || ch <= 0 || cw > 8192 || ch > 8192)
				return false;
			*out_w = (int) cw;
			*out_h = (int) ch;
			return true;
		}
	}
	return false;
#  endif
}
#endif

static emacs_value
f_render_canvas (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
#ifdef ETAF_EMACS_HAS_CANVAS
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx || !ctx->render)
		return Qnil;
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire))
		return Qnil;
	intmax_t req_w = env->extract_integer(env, args[2]);
	ETAF_RET_ON_EXIT(env, NULL);
	intmax_t req_h = env->extract_integer(env, args[3]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (req_w <= 0 || req_h <= 0 || req_w > 8192 || req_h > 8192)
		return Qnil;
	int canvas_w = 0;
	int canvas_h = 0;
	if (!etaf_canvas_get_dims(env, args[1], &canvas_w, &canvas_h))
		return etaf_env_exit_p(env) ? NULL : Qnil;
	if (req_w > canvas_w || req_h > canvas_h)
		return Qnil;
	int width = (int) req_w;
	int height = (int) req_h;
	uint32_t *pixels = env->canvas_data(env, args[1]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!pixels)
		return Qnil;
	etaf_sw_lock(ctx);
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire)
	    || atomic_load_explicit(&ctx->destroyed, memory_order_acquire)
	    || !ctx->render) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}
	size_t stride = 0;
	if (!etaf_mpv_render_sw(ctx, width, height, "bgr0", &stride)) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}
	for (int y = 0; y < height; y++) {
		const uint32_t *src = (const uint32_t *) (ctx->sw_buf + (size_t) y * stride);
		uint32_t *dst = pixels + (size_t) y * (size_t) canvas_w;
		for (int x = 0; x < width; x++)
			dst[x] = src[x] | 0xFF000000u;
	}
	etaf_sw_unlock(ctx);
	return etaf_intern(env, "t");
#else
	(void) args;
	return etaf_intern(env, "nil");
#endif
}

static emacs_value
f_render_raw (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	emacs_value Qnil = etaf_intern(env, "nil");
	ETAF_RET_ON_EXIT(env, NULL);
	etaf_mpv_ctx *ctx = etaf_extract_ctx(env, args[0]);
	ETAF_RET_ON_EXIT(env, NULL);
	if (!ctx || !ctx->render)
		return Qnil;
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire))
		return Qnil;
	intmax_t req_w = env->extract_integer(env, args[1]);
	ETAF_RET_ON_EXIT(env, NULL);
	intmax_t req_h = env->extract_integer(env, args[2]);
	ETAF_RET_ON_EXIT(env, NULL);
	emacs_value Qgray = etaf_intern(env, "gray");
	ETAF_RET_ON_EXIT(env, NULL);
	bool gray = env->eq(env, args[3], Qgray);
	ETAF_RET_ON_EXIT(env, NULL);
	if (req_w <= 0 || req_h <= 0 || req_w > 2048 || req_h > 2048)
		return Qnil;
	int width = (int) req_w;
	int height = (int) req_h;

	etaf_sw_lock(ctx);
	if (atomic_load_explicit(&ctx->async_active, memory_order_acquire)
	    || atomic_load_explicit(&ctx->destroyed, memory_order_acquire)
	    || !ctx->render) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}
	size_t stride = 0;
	if (!etaf_mpv_render_sw(ctx, width, height, "rgb0", &stride)) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}

	size_t total = (size_t) width * (size_t) height * (gray ? 1u : 3u);
	if (!etaf_mpv_ensure_out_buf(ctx, total)) {
		etaf_sw_unlock(ctx);
		return Qnil;
	}

	uint8_t *dst = ctx->out_buf;
	if (gray) {
		for (int y = 0; y < height; y++) {
			const uint8_t *src = ctx->sw_buf + (size_t) y * stride;
			for (int x = 0; x < width; x++) {
				*dst++ = (uint8_t) ((77u * src[0] + 150u * src[1] + 29u * src[2]) >> 8);
				src += 4;
			}
		}
	} else {
		for (int y = 0; y < height; y++) {
			const uint8_t *src = ctx->sw_buf + (size_t) y * stride;
			for (int x = 0; x < width; x++) {
				dst[0] = src[0];
				dst[1] = src[1];
				dst[2] = src[2];
				dst += 3;
				src += 4;
			}
		}
	}
	emacs_value out = env->make_unibyte_string(env, (const char *) ctx->out_buf,
	                                           (ptrdiff_t) total);
	etaf_sw_unlock(ctx);
	return etaf_env_exit_p(env) ? NULL : out;
}

int
emacs_module_init (struct emacs_runtime *runtime)
{
	if ((size_t) runtime->size < sizeof(*runtime))
		return 1;
	emacs_env *env = runtime->get_environment(runtime);
	if ((size_t) env->size < sizeof(*env))
		return 2;
	emacs_value defalias = etaf_intern(env, "defalias");
	if (etaf_env_exit_p(env))
		return 1;
	struct {
		const char *name;
		ptrdiff_t min, max;
		emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *);
	} fns[] = {
		{ "etaf-video-mpv--native-available-p", 0, 1, f_available_p },
		{ "etaf-video-mpv--native-version", 0, 0, f_version },
		{ "etaf-video-mpv--native-create", 0, 1, f_create },
		{ "etaf-video-mpv--native-register-egfx", 1, 1, f_register_egfx },
		{ "etaf-video-mpv--native-create-egfx", 0, 1, f_create_egfx },
		{ "etaf-video-mpv--native-destroy", 1, 1, f_destroy },
		{ "etaf-video-mpv--native-command", 2, 2, f_command },
		{ "etaf-video-mpv--native-set-property", 3, 3, f_set_property },
		{ "etaf-video-mpv--native-get-property", 2, 3, f_get_property },
		{ "etaf-video-mpv--native-poll-events", 1, 1, f_poll_events },
		{ "etaf-video-mpv--native-frame-ready-p", 1, 1, f_frame_ready_p },
		{ "etaf-video-mpv--native-render-ppm", 3, 3, f_render_ppm },
		{ "etaf-video-mpv--native-render-tiff", 3, 3, f_render_tiff },
		{ "etaf-video-mpv--native-render-tiff-file", 4, 4, f_render_tiff_file },
		{ "etaf-video-mpv--native-async-start", 4, 5, f_async_start },
		{ "etaf-video-mpv--native-async-resize", 3, 3, f_async_resize },
		{ "etaf-video-mpv--native-async-take", 1, 1, f_async_take },
		{ "etaf-video-mpv--native-render-canvas", 4, 4, f_render_canvas },
		{ "etaf-video-mpv--native-render-raw", 4, 4, f_render_raw },
	};
	for (size_t i = 0; i < sizeof fns / sizeof fns[0]; i++) {
		emacs_value fn = env->make_function(
			env, fns[i].min, fns[i].max, fns[i].fn, "", NULL);
		if (etaf_env_exit_p(env))
			return 1;
		emacs_value sym = etaf_intern(env, fns[i].name);
		if (etaf_env_exit_p(env))
			return 1;
		emacs_value a[2] = { sym, fn };
		env->funcall(env, defalias, 2, a);
		if (etaf_env_exit_p(env))
			return 1;
	}
	return 0;
}
