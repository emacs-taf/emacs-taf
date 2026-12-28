/* etaf-video-mpv-macos.m --- Single-pass triple-buffered IOSurface CALayer bridge  -*- objc -*-

   Keeps `egfx' 100% pure Metal (zero OpenGL / CAOpenGLLayer in egfx) while
   giving `libmpv' single-pass, zero-copy VideoToolbox hardware playback on
   macOS with minimal CPU and GPU usage:

   1. Loads CGL / OpenGL symbols dynamically via `dlopen' inside this module
      only (zero link-time OpenGL.framework dependency) and creates a private
      offscreen OpenGL 3.2 Core context.
   2. Maintains a triple-buffered ring of GPU-resident `IOSurfaceRef' (BGRA8)
      FBOs (`CGLTexImageIOSurface2D`) and checks `IOSurfaceIsInUse' so
      WindowServer and CPU snapshot readbacks never race with libmpv writes.
   3. Presents directly by assigning `videoLayer.contents = (__bridge id)iosurf`
      on a child `CALayer` attached to `egfx''s host layer — ZERO Metal
      command queue, ZERO `CAMetalDrawable`, ZERO second full-screen shader
      copy pass, and ZERO CPU pixel work.
   4. Guards all main-queue `CALayer` mutations with an atomic generation and
      destroyed gate so in-flight async blocks can never resurrect a torn-down
      layer.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "etaf-video-mpv-internal.h"

#define ETAF_MACOS_SLOTS 3

/* -------------------------------------------------------------------------
   Runtime-loaded CGL + minimal GL constants & entry points (zero GL headers)
   ------------------------------------------------------------------------- */

typedef struct _CGLContextObject *etaf_cgl_ctx_t;
typedef struct _CGLPixelFormatObject *etaf_cgl_pf_t;
typedef int etaf_cgl_err_t;
typedef unsigned int etaf_gluint_t;
typedef unsigned int etaf_glenum_t;
typedef int etaf_glint_t;
typedef int etaf_glsizei_t;

enum {
	ETAF_CGL_PFA_ACCELERATED            = 73,
	ETAF_CGL_PFA_COLOR_SIZE             = 8,
	ETAF_CGL_PFA_ALPHA_SIZE             = 11,
	ETAF_CGL_PFA_ALLOW_OFFLINE          = 96,
	ETAF_CGL_PFA_OPENGL_PROFILE         = 99,
	ETAF_CGL_OGLP_VERSION_3_2_CORE      = 0x3200,
};

enum {
	ETAF_GL_TEXTURE_RECTANGLE           = 0x84F5,
	ETAF_GL_RGBA                        = 0x1908,
	ETAF_GL_BGRA                        = 0x80E1,
	ETAF_GL_UNSIGNED_INT_8_8_8_8_REV    = 0x8367,
	ETAF_GL_TEXTURE_MIN_FILTER          = 0x2801,
	ETAF_GL_TEXTURE_MAG_FILTER          = 0x2800,
	ETAF_GL_TEXTURE_WRAP_S              = 0x2802,
	ETAF_GL_TEXTURE_WRAP_T              = 0x2803,
	ETAF_GL_LINEAR                      = 0x2601,
	ETAF_GL_CLAMP_TO_EDGE               = 0x812F,
	ETAF_GL_FRAMEBUFFER                 = 0x8D40,
	ETAF_GL_COLOR_ATTACHMENT0           = 0x8CE0,
	ETAF_GL_FRAMEBUFFER_COMPLETE        = 0x8CD5,
};

typedef struct {
	bool loaded;
	bool ready;
	void *lib;
	etaf_cgl_err_t (*CGLChoosePixelFormat)(const int *, etaf_cgl_pf_t *, etaf_glint_t *);
	etaf_cgl_err_t (*CGLDestroyPixelFormat)(etaf_cgl_pf_t);
	etaf_cgl_err_t (*CGLCreateContext)(etaf_cgl_pf_t, etaf_cgl_ctx_t, etaf_cgl_ctx_t *);
	etaf_cgl_err_t (*CGLDestroyContext)(etaf_cgl_ctx_t);
	etaf_cgl_err_t (*CGLSetCurrentContext)(etaf_cgl_ctx_t);
	etaf_cgl_ctx_t (*CGLGetCurrentContext)(void);
	etaf_cgl_err_t (*CGLTexImageIOSurface2D)(etaf_cgl_ctx_t, etaf_glenum_t,
	                                         etaf_glenum_t, etaf_glsizei_t, etaf_glsizei_t,
	                                         etaf_glenum_t, etaf_glenum_t,
	                                         IOSurfaceRef, etaf_gluint_t);
	void (*glGenTextures)(etaf_glsizei_t, etaf_gluint_t *);
	void (*glDeleteTextures)(etaf_glsizei_t, const etaf_gluint_t *);
	void (*glBindTexture)(etaf_glenum_t, etaf_gluint_t);
	void (*glTexParameteri)(etaf_glenum_t, etaf_glenum_t, etaf_glint_t);
	void (*glGenFramebuffers)(etaf_glsizei_t, etaf_gluint_t *);
	void (*glDeleteFramebuffers)(etaf_glsizei_t, const etaf_gluint_t *);
	void (*glBindFramebuffer)(etaf_glenum_t, etaf_gluint_t);
	void (*glFramebufferTexture2D)(etaf_glenum_t, etaf_glenum_t, etaf_glenum_t,
	                               etaf_gluint_t, etaf_glint_t);
	etaf_glenum_t (*glCheckFramebufferStatus)(etaf_glenum_t);
	void (*glFlush)(void);
	void (*glFinish)(void);
} etaf_cgl_api_t;

static etaf_cgl_api_t g_cgl;
static dispatch_once_t g_cgl_once;

typedef struct {
	atomic_int refs;
	atomic_bool destroyed;
	atomic_uint_fast64_t generation;
	atomic_bool frame_sync_pending;
} etaf_macos_gate_t;

static etaf_macos_gate_t *
etaf_macos_gate_create (void)
{
	etaf_macos_gate_t *gate = calloc(1, sizeof *gate);
	if (!gate)
		return NULL;
	atomic_init(&gate->refs, 1);
	atomic_init(&gate->destroyed, false);
	atomic_init(&gate->generation, 1);
	atomic_init(&gate->frame_sync_pending, false);
	return gate;
}

static inline void
etaf_macos_gate_retain (etaf_macos_gate_t *gate)
{
	if (gate)
		atomic_fetch_add_explicit(&gate->refs, 1, memory_order_relaxed);
}

static inline void
etaf_macos_gate_release (etaf_macos_gate_t *gate)
{
	if (gate && atomic_fetch_sub_explicit(&gate->refs, 1, memory_order_acq_rel) == 1)
		free(gate);
}

static inline void
etaf_macos_on_main (dispatch_block_t block)
{
	if ([NSThread isMainThread])
		block();
	else
		dispatch_async(dispatch_get_main_queue(), block);
}

static bool
etaf_cgl_ensure_loaded (void)
{
	dispatch_once(&g_cgl_once, ^{
		g_cgl.loaded = true;
		g_cgl.lib = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL",
		                   RTLD_LAZY | RTLD_LOCAL);
		if (!g_cgl.lib)
			return;
#define SYM(f) do { *(void **) (&g_cgl.f) = dlsym(g_cgl.lib, #f); if (!g_cgl.f) return; } while (0)
		SYM(CGLChoosePixelFormat);
		SYM(CGLDestroyPixelFormat);
		SYM(CGLCreateContext);
		SYM(CGLDestroyContext);
		SYM(CGLSetCurrentContext);
		SYM(CGLGetCurrentContext);
		SYM(CGLTexImageIOSurface2D);
		SYM(glGenTextures);
		SYM(glDeleteTextures);
		SYM(glBindTexture);
		SYM(glTexParameteri);
		SYM(glGenFramebuffers);
		SYM(glDeleteFramebuffers);
		SYM(glBindFramebuffer);
		SYM(glFramebufferTexture2D);
		SYM(glCheckFramebufferStatus);
		SYM(glFlush);
		SYM(glFinish);
#undef SYM
		g_cgl.ready = true;
	});
	return g_cgl.ready;
}

static void *
etaf_cgl_get_proc (void *ctx, const char *name)
{
	(void) ctx;
	if (!g_cgl.lib || !name)
		return NULL;
	return dlsym(g_cgl.lib, name);
}

/* -------------------------------------------------------------------------
   Triple-buffered IOSurface + direct CoreAnimation CALayer presenter
   ------------------------------------------------------------------------- */

struct etaf_mpv_macos_gpu {
	const etaf_mpv_api *api;
	mpv_render_context *mpv_rc;
	etaf_cgl_ctx_t cgl;
	pthread_mutex_t surface_mu;
	bool surface_mu_inited;
	etaf_macos_gate_t *gate;
	etaf_gluint_t fbo[ETAF_MACOS_SLOTS];
	etaf_gluint_t gl_tex[ETAF_MACOS_SLOTS];
	IOSurfaceRef iosurf[ETAF_MACOS_SLOTS];
	CFTypeRef host_layer_ref;
	CFTypeRef video_layer_ref;
	int cur_slot;
	int surf_w;
	int surf_h;
	atomic_bool has_frame;
};

static void
etaf_mpv_macos_release_surfaces (etaf_mpv_macos_gpu_t *g)
{
	if (!g)
		return;
	uint64_t next_gen = 0;
	if (g->gate)
		next_gen = atomic_fetch_add_explicit(&g->gate->generation, 1,
		                                     memory_order_acq_rel) + 1u;

	IOSurfaceRef old_surfs[ETAF_MACOS_SLOTS] = { NULL, NULL, NULL };
	etaf_gluint_t old_fbos[ETAF_MACOS_SLOTS] = { 0, 0, 0 };
	etaf_gluint_t old_texs[ETAF_MACOS_SLOTS] = { 0, 0, 0 };

	if (g->surface_mu_inited)
		pthread_mutex_lock(&g->surface_mu);
	atomic_store_explicit(&g->has_frame, false, memory_order_release);
	for (int i = 0; i < ETAF_MACOS_SLOTS; i++) {
		old_surfs[i] = g->iosurf[i];
		g->iosurf[i] = NULL;
		old_fbos[i] = g->fbo[i];
		g->fbo[i] = 0;
		old_texs[i] = g->gl_tex[i];
		g->gl_tex[i] = 0;
	}
	g->surf_w = 0;
	g->surf_h = 0;
	g->cur_slot = 0;
	if (g->surface_mu_inited)
		pthread_mutex_unlock(&g->surface_mu);

	if (g->video_layer_ref && g->gate) {
		CALayer *vl = (__bridge CALayer *) g->video_layer_ref;
		etaf_macos_gate_t *gate = g->gate;
		etaf_macos_gate_retain(gate);
		etaf_macos_on_main(^{
			if (!atomic_load_explicit(&gate->destroyed, memory_order_acquire)
			    && atomic_load_explicit(&gate->generation, memory_order_acquire) == next_gen) {
				[CATransaction begin];
				[CATransaction setDisableActions:YES];
				vl.contents = nil;
				[CATransaction commit];
			}
			etaf_macos_gate_release(gate);
		});
	}
	if (g->cgl) {
		etaf_cgl_ctx_t prev = g_cgl.CGLGetCurrentContext();
		g_cgl.CGLSetCurrentContext(g->cgl);
		for (int i = 0; i < ETAF_MACOS_SLOTS; i++) {
			if (old_fbos[i])
				g_cgl.glDeleteFramebuffers(1, &old_fbos[i]);
			if (old_texs[i])
				g_cgl.glDeleteTextures(1, &old_texs[i]);
		}
		g_cgl.CGLSetCurrentContext(prev);
	}
	for (int i = 0; i < ETAF_MACOS_SLOTS; i++) {
		if (old_surfs[i])
			CFRelease(old_surfs[i]);
	}
}

static bool
etaf_mpv_macos_alloc_slot (etaf_cgl_ctx_t cgl, int w, int h,
                           IOSurfaceRef *out_surf, etaf_gluint_t *out_tex,
                           etaf_gluint_t *out_fbo)
{
	const size_t bpe = 4u;
	const size_t bpr = (((size_t) w * bpe) + 63u) & ~(size_t) 63u;
	NSDictionary *props = @{
		(NSString *) kIOSurfaceWidth:           @(w),
		(NSString *) kIOSurfaceHeight:          @(h),
		(NSString *) kIOSurfaceBytesPerElement: @(bpe),
		(NSString *) kIOSurfaceBytesPerRow:     @(bpr),
		(NSString *) kIOSurfaceAllocSize:       @(bpr * (size_t) h),
		(NSString *) kIOSurfacePixelFormat:     @(0x42475241u), /* 'BGRA' */
	};
	IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef) props);
	if (!surf)
		return false;

	etaf_gluint_t tex = 0, fbo = 0;
	g_cgl.glGenTextures(1, &tex);
	g_cgl.glBindTexture(ETAF_GL_TEXTURE_RECTANGLE, tex);
	g_cgl.glTexParameteri(ETAF_GL_TEXTURE_RECTANGLE, ETAF_GL_TEXTURE_MIN_FILTER, ETAF_GL_LINEAR);
	g_cgl.glTexParameteri(ETAF_GL_TEXTURE_RECTANGLE, ETAF_GL_TEXTURE_MAG_FILTER, ETAF_GL_LINEAR);
	g_cgl.glTexParameteri(ETAF_GL_TEXTURE_RECTANGLE, ETAF_GL_TEXTURE_WRAP_S, ETAF_GL_CLAMP_TO_EDGE);
	g_cgl.glTexParameteri(ETAF_GL_TEXTURE_RECTANGLE, ETAF_GL_TEXTURE_WRAP_T, ETAF_GL_CLAMP_TO_EDGE);

	etaf_cgl_err_t cerr = g_cgl.CGLTexImageIOSurface2D(
		cgl, ETAF_GL_TEXTURE_RECTANGLE, ETAF_GL_RGBA, w, h,
		ETAF_GL_BGRA, ETAF_GL_UNSIGNED_INT_8_8_8_8_REV, surf, 0);
	if (cerr != 0) {
		g_cgl.glBindTexture(ETAF_GL_TEXTURE_RECTANGLE, 0);
		g_cgl.glDeleteTextures(1, &tex);
		CFRelease(surf);
		return false;
	}

	g_cgl.glGenFramebuffers(1, &fbo);
	g_cgl.glBindFramebuffer(ETAF_GL_FRAMEBUFFER, fbo);
	g_cgl.glFramebufferTexture2D(ETAF_GL_FRAMEBUFFER, ETAF_GL_COLOR_ATTACHMENT0,
	                             ETAF_GL_TEXTURE_RECTANGLE, tex, 0);
	etaf_glenum_t status = g_cgl.glCheckFramebufferStatus(ETAF_GL_FRAMEBUFFER);
	g_cgl.glBindFramebuffer(ETAF_GL_FRAMEBUFFER, 0);
	g_cgl.glBindTexture(ETAF_GL_TEXTURE_RECTANGLE, 0);

	if (status != ETAF_GL_FRAMEBUFFER_COMPLETE) {
		g_cgl.glDeleteFramebuffers(1, &fbo);
		g_cgl.glDeleteTextures(1, &tex);
		CFRelease(surf);
		return false;
	}

	*out_surf = surf;
	*out_tex = tex;
	*out_fbo = fbo;
	return true;
}

static bool
etaf_mpv_macos_ensure_surfaces (etaf_mpv_macos_gpu_t *g, int w, int h)
{
	if (!g || w <= 0 || h <= 0)
		return false;
	pthread_mutex_lock(&g->surface_mu);
	bool ready = (g->surf_w == w && g->surf_h == h);
	for (int i = 0; ready && i < ETAF_MACOS_SLOTS; i++) {
		if (!g->iosurf[i] || !g->fbo[i])
			ready = false;
	}
	pthread_mutex_unlock(&g->surface_mu);
	if (ready)
		return true;

	etaf_mpv_macos_release_surfaces(g);

	IOSurfaceRef new_surfs[ETAF_MACOS_SLOTS] = { NULL, NULL, NULL };
	etaf_gluint_t new_texs[ETAF_MACOS_SLOTS] = { 0, 0, 0 };
	etaf_gluint_t new_fbos[ETAF_MACOS_SLOTS] = { 0, 0, 0 };

	etaf_cgl_ctx_t prev = g_cgl.CGLGetCurrentContext();
	g_cgl.CGLSetCurrentContext(g->cgl);
	bool ok = true;
	for (int i = 0; i < ETAF_MACOS_SLOTS; i++) {
		if (!etaf_mpv_macos_alloc_slot(g->cgl, w, h,
		                               &new_surfs[i], &new_texs[i], &new_fbos[i])) {
			ok = false;
			break;
		}
	}
	if (!ok) {
		for (int i = 0; i < ETAF_MACOS_SLOTS; i++) {
			if (new_fbos[i])
				g_cgl.glDeleteFramebuffers(1, &new_fbos[i]);
			if (new_texs[i])
				g_cgl.glDeleteTextures(1, &new_texs[i]);
			if (new_surfs[i])
				CFRelease(new_surfs[i]);
		}
		g_cgl.CGLSetCurrentContext(prev);
		return false;
	}
	g_cgl.CGLSetCurrentContext(prev);

	pthread_mutex_lock(&g->surface_mu);
	for (int i = 0; i < ETAF_MACOS_SLOTS; i++) {
		g->iosurf[i] = new_surfs[i];
		g->gl_tex[i] = new_texs[i];
		g->fbo[i] = new_fbos[i];
	}
	g->surf_w = w;
	g->surf_h = h;
	g->cur_slot = 0;
	pthread_mutex_unlock(&g->surface_mu);
	return true;
}

etaf_mpv_macos_gpu_t *
etaf_mpv_macos_gpu_create (const etaf_mpv_api *api,
                           mpv_handle *mpv,
                           void *metal_device,
                           void *metal_layer,
                           etaf_mpv_render_update_fn cb,
                           void *cb_ctx)
{
	(void) metal_device;
	if (!api || !mpv || !metal_layer)
		return NULL;
	if (!etaf_cgl_ensure_loaded())
		return NULL;

	@autoreleasepool {
		CALayer *host_layer = (__bridge CALayer *) metal_layer;

		const int attrs_hw[] = {
			ETAF_CGL_PFA_OPENGL_PROFILE, ETAF_CGL_OGLP_VERSION_3_2_CORE,
			ETAF_CGL_PFA_ACCELERATED,
			ETAF_CGL_PFA_COLOR_SIZE, 24,
			ETAF_CGL_PFA_ALPHA_SIZE, 8,
			ETAF_CGL_PFA_ALLOW_OFFLINE,
			0
		};
		const int attrs_any[] = {
			ETAF_CGL_PFA_OPENGL_PROFILE, ETAF_CGL_OGLP_VERSION_3_2_CORE,
			ETAF_CGL_PFA_COLOR_SIZE, 24,
			ETAF_CGL_PFA_ALPHA_SIZE, 8,
			0
		};
		etaf_cgl_pf_t pf = NULL;
		etaf_glint_t npix = 0;
		if (g_cgl.CGLChoosePixelFormat(attrs_hw, &pf, &npix) != 0 || !pf) {
			if (g_cgl.CGLChoosePixelFormat(attrs_any, &pf, &npix) != 0 || !pf)
				return NULL;
		}
		etaf_cgl_ctx_t cgl = NULL;
		etaf_cgl_err_t cerr = g_cgl.CGLCreateContext(pf, NULL, &cgl);
		g_cgl.CGLDestroyPixelFormat(pf);
		if (cerr != 0 || !cgl)
			return NULL;

		etaf_mpv_macos_gpu_t *g = calloc(1, sizeof *g);
		if (!g) {
			g_cgl.CGLDestroyContext(cgl);
			return NULL;
		}
		if (pthread_mutex_init(&g->surface_mu, NULL) != 0) {
			free(g);
			g_cgl.CGLDestroyContext(cgl);
			return NULL;
		}
		g->surface_mu_inited = true;
		g->gate = etaf_macos_gate_create();
		if (!g->gate) {
			pthread_mutex_destroy(&g->surface_mu);
			free(g);
			g_cgl.CGLDestroyContext(cgl);
			return NULL;
		}
		atomic_init(&g->has_frame, false);
		g->api = api;
		g->cgl = cgl;
		g->host_layer_ref = CFBridgingRetain(host_layer);

		CALayer *vl = [CALayer layer];
		g->video_layer_ref = CFBridgingRetain(vl);
		etaf_macos_gate_t *gate = g->gate;
		etaf_macos_gate_retain(gate);
		etaf_macos_on_main(^{
			if (!atomic_load_explicit(&gate->destroyed, memory_order_acquire)) {
				[CATransaction begin];
				[CATransaction setDisableActions:YES];
				vl.opaque = YES;
				vl.contentsGravity = kCAGravityResize;
				vl.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
				vl.frame = host_layer.bounds;
				vl.actions = @{
					@"contents": [NSNull null],
					@"bounds":   [NSNull null],
					@"position": [NSNull null],
					@"frame":    [NSNull null],
				};
				[host_layer addSublayer:vl];
				[CATransaction commit];
			}
			etaf_macos_gate_release(gate);
		});

		etaf_cgl_ctx_t prev = g_cgl.CGLGetCurrentContext();
		g_cgl.CGLSetCurrentContext(cgl);
		etaf_mpv_opengl_init_params gl_init = {
			.get_proc_address = etaf_cgl_get_proc,
			.get_proc_address_ctx = NULL,
		};
		etaf_mpv_render_param params[] = {
			{ ETAF_MPV_RP_API_TYPE, (void *) "opengl" },
			{ ETAF_MPV_RP_OPENGL_INIT_PARAMS, &gl_init },
			{ ETAF_MPV_RP_INVALID, NULL },
		};
		int rc = api->render_context_create(&g->mpv_rc, mpv, params);
		g_cgl.CGLSetCurrentContext(prev);
		if (rc < 0 || !g->mpv_rc) {
			etaf_mpv_macos_gpu_destroy(g);
			return NULL;
		}

		api->render_context_set_update_callback(g->mpv_rc, cb, cb_ctx);
		return g;
	}
}

bool
etaf_mpv_macos_gpu_render (etaf_mpv_macos_gpu_t *g, int phys_w, int phys_h,
                           bool visible, bool *out_swapped)
{
	if (out_swapped)
		*out_swapped = false;
	if (!g || !g->mpv_rc || !g->cgl || !g->gate)
		return false;
	if (atomic_load_explicit(&g->gate->destroyed, memory_order_acquire))
		return false;

	@autoreleasepool {
		uint64_t flags = g->api->render_context_update(g->mpv_rc);
		if (!visible || phys_w <= 0 || phys_h <= 0) {
			if (flags & ETAF_MPV_RENDER_UPDATE_FRAME) {
				etaf_cgl_ctx_t prev = g_cgl.CGLGetCurrentContext();
				g_cgl.CGLSetCurrentContext(g->cgl);
				int skip = 1;
				int block = 0;
				etaf_mpv_render_param rp[] = {
					{ ETAF_MPV_RP_SKIP_RENDERING, &skip },
					{ ETAF_MPV_RP_BLOCK_FOR_TARGET_TIME, &block },
					{ ETAF_MPV_RP_INVALID, NULL },
				};
				if (g->api->render_context_render(g->mpv_rc, rp) >= 0) {
					g->api->render_context_report_swap(g->mpv_rc);
					if (out_swapped)
						*out_swapped = true;
				}
				g_cgl.CGLSetCurrentContext(prev);
			}
			return false;
		}

		CALayer *host_layer = (__bridge CALayer *) g->host_layer_ref;
		CALayer *vl = (__bridge CALayer *) g->video_layer_ref;
		pthread_mutex_lock(&g->surface_mu);
		bool resized = (g->surf_w != phys_w || g->surf_h != phys_h);
		bool has_frame = atomic_load_explicit(&g->has_frame, memory_order_acquire);
		pthread_mutex_unlock(&g->surface_mu);

		/* Do ZERO GPU work when libmpv has no new video frame and size is unchanged. */
		bool need_render = (flags & ETAF_MPV_RENDER_UPDATE_FRAME) != 0
			|| !has_frame || resized;
		if (!need_render) {
			if (host_layer && vl
			    && !atomic_exchange_explicit(&g->gate->frame_sync_pending, true,
			                                 memory_order_acq_rel)) {
				etaf_macos_gate_t *gate = g->gate;
				etaf_macos_gate_retain(gate);
				etaf_macos_on_main(^{
					atomic_store_explicit(&gate->frame_sync_pending, false,
					                      memory_order_release);
					if (!atomic_load_explicit(&gate->destroyed, memory_order_acquire)) {
						CGRect hb = host_layer.bounds;
						CGRect vf = vl.frame;
						if (vf.origin.x != hb.origin.x || vf.origin.y != hb.origin.y
						    || vf.size.width != hb.size.width || vf.size.height != hb.size.height) {
							[CATransaction begin];
							[CATransaction setDisableActions:YES];
							vl.frame = hb;
							[CATransaction commit];
						}
					}
					etaf_macos_gate_release(gate);
				});
			}
			return false;
		}

		if (!etaf_mpv_macos_ensure_surfaces(g, phys_w, phys_h))
			return false;

		/* Pick a triple-buffer slot not currently displayed and not in use by WindowServer. */
		pthread_mutex_lock(&g->surface_mu);
		int cur = g->cur_slot;
		int next = (cur + 1) % ETAF_MACOS_SLOTS;
		for (int i = 1; i < ETAF_MACOS_SLOTS; i++) {
			int cand = (cur + i) % ETAF_MACOS_SLOTS;
			if (g->iosurf[cand] && !IOSurfaceIsInUse(g->iosurf[cand])) {
				next = cand;
				break;
			}
		}
		etaf_gluint_t target_fbo = g->fbo[next];
		pthread_mutex_unlock(&g->surface_mu);

		etaf_cgl_ctx_t prev = g_cgl.CGLGetCurrentContext();
		g_cgl.CGLSetCurrentContext(g->cgl);
		etaf_mpv_opengl_fbo fbo = {
			.fbo = (int) target_fbo,
			.w = phys_w,
			.h = phys_h,
			.internal_format = 0,
		};
		/* CALayer.contents maps IOSurface row 0 to the top edge, matching
		   libmpv's flip_y = 0 OpenGL FBO output. */
		int flip_y = 0;
		int block = 0;
		etaf_mpv_render_param rp[] = {
			{ ETAF_MPV_RP_OPENGL_FBO, &fbo },
			{ ETAF_MPV_RP_FLIP_Y, &flip_y },
			{ ETAF_MPV_RP_BLOCK_FOR_TARGET_TIME, &block },
			{ ETAF_MPV_RP_INVALID, NULL },
		};
		int rc = g->api->render_context_render(g->mpv_rc, rp);
		IOSurfaceRef publish_surf = NULL;
		uint64_t publish_gen = 0;
		if (rc >= 0) {
			/* Wait for GL commands targeting the IOSurface to finish before
			   publishing to WindowServer or exposing it to CPU readbacks. */
			g_cgl.glFinish();
			g->api->render_context_report_swap(g->mpv_rc);
			pthread_mutex_lock(&g->surface_mu);
			if (g->iosurf[next]) {
				g->cur_slot = next;
				atomic_store_explicit(&g->has_frame, true, memory_order_release);
				publish_surf = g->iosurf[next];
				CFRetain(publish_surf);
				publish_gen = atomic_load_explicit(&g->gate->generation,
				                                   memory_order_acquire);
			}
			pthread_mutex_unlock(&g->surface_mu);
			if (out_swapped)
				*out_swapped = true;
		}
		g_cgl.CGLSetCurrentContext(prev);

		if (rc >= 0 && vl && publish_surf) {
			etaf_macos_gate_t *gate = g->gate;
			etaf_macos_gate_retain(gate);
			etaf_macos_on_main(^{
				if (!atomic_load_explicit(&gate->destroyed, memory_order_acquire)
				    && atomic_load_explicit(&gate->generation, memory_order_acquire) == publish_gen) {
					[CATransaction begin];
					[CATransaction setDisableActions:YES];
					if (host_layer) {
						CGRect hb = host_layer.bounds;
						CGRect vf = vl.frame;
						if (vf.origin.x != hb.origin.x || vf.origin.y != hb.origin.y
						    || vf.size.width != hb.size.width || vf.size.height != hb.size.height) {
							vl.frame = hb;
						}
					}
					vl.contents = (__bridge id) publish_surf;
					[CATransaction commit];
				}
				CFRelease(publish_surf);
				etaf_macos_gate_release(gate);
			});
			return true;
		}
		if (publish_surf)
			CFRelease(publish_surf);
		return false;
	}
}

bool
etaf_mpv_macos_gpu_grab_rgba (etaf_mpv_macos_gpu_t *g, int w, int h, uint8_t *dst_rgba)
{
	if (!g || !dst_rgba || w <= 0 || h <= 0 || !g->surface_mu_inited)
		return false;
	IOSurfaceRef surf = NULL;
	pthread_mutex_lock(&g->surface_mu);
	if (atomic_load_explicit(&g->has_frame, memory_order_acquire)
	    && g->cur_slot >= 0 && g->cur_slot < ETAF_MACOS_SLOTS
	    && g->iosurf[g->cur_slot]) {
		surf = g->iosurf[g->cur_slot];
		CFRetain(surf);
	}
	pthread_mutex_unlock(&g->surface_mu);
	if (!surf)
		return false;

	if (IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL) != kIOReturnSuccess) {
		CFRelease(surf);
		return false;
	}
	const uint8_t *base = (const uint8_t *) IOSurfaceGetBaseAddress(surf);
	int sw = (int) IOSurfaceGetWidth(surf);
	int sh = (int) IOSurfaceGetHeight(surf);
	size_t bpr = IOSurfaceGetBytesPerRow(surf);
	bool ok = false;
	if (base && sw > 0 && sh > 0 && bpr >= (size_t) sw * 4u) {
		for (int y = 0; y < h; y++) {
			int sy = (int) ((int64_t) y * sh / h);
			if (sy >= sh) sy = sh - 1;
			const uint8_t *srow = base + (size_t) sy * bpr;
			uint8_t *drow = dst_rgba + (size_t) y * (size_t) w * 4u;
			for (int x = 0; x < w; x++) {
				int sx = (int) ((int64_t) x * sw / w);
				if (sx >= sw) sx = sw - 1;
				const uint8_t *p = srow + (size_t) sx * 4u;
				drow[x * 4 + 0] = p[2]; /* R */
				drow[x * 4 + 1] = p[1]; /* G */
				drow[x * 4 + 2] = p[0]; /* B */
				drow[x * 4 + 3] = 255u; /* A */
			}
		}
		ok = true;
	}
	IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
	CFRelease(surf);
	return ok;
}

void
etaf_mpv_macos_gpu_destroy (etaf_mpv_macos_gpu_t *g)
{
	if (!g)
		return;
	@autoreleasepool {
		if (g->gate) {
			atomic_store_explicit(&g->gate->destroyed, true, memory_order_release);
			atomic_fetch_add_explicit(&g->gate->generation, 1, memory_order_acq_rel);
		}
		if (g->mpv_rc) {
			g->api->render_context_set_update_callback(g->mpv_rc, NULL, NULL);
			etaf_cgl_ctx_t prev = g_cgl.CGLGetCurrentContext();
			g_cgl.CGLSetCurrentContext(g->cgl);
			g->api->render_context_free(g->mpv_rc);
			g_cgl.CGLSetCurrentContext(prev);
			g->mpv_rc = NULL;
		}
		etaf_mpv_macos_release_surfaces(g);
		if (g->video_layer_ref) {
			CALayer *vl = (__bridge_transfer CALayer *) g->video_layer_ref;
			g->video_layer_ref = NULL;
			etaf_macos_on_main(^{
				[CATransaction begin];
				[CATransaction setDisableActions:YES];
				vl.contents = nil;
				[vl removeFromSuperlayer];
				[CATransaction commit];
			});
		}
		if (g->host_layer_ref) {
			CALayer *hl = (__bridge_transfer CALayer *) g->host_layer_ref;
			g->host_layer_ref = NULL;
			etaf_macos_on_main(^{
				(void) hl;
			});
		}
		if (g->cgl) {
			etaf_cgl_ctx_t prev = g_cgl.CGLGetCurrentContext();
			if (prev == g->cgl)
				g_cgl.CGLSetCurrentContext(NULL);
			g_cgl.CGLDestroyContext(g->cgl);
			g->cgl = NULL;
		}
	}
	if (g->gate) {
		etaf_macos_gate_release(g->gate);
		g->gate = NULL;
	}
	if (g->surface_mu_inited) {
		pthread_mutex_destroy(&g->surface_mu);
		g->surface_mu_inited = false;
	}
	free(g);
}
