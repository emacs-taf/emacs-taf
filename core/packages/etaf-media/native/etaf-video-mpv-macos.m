/* etaf-video-mpv-macos.m --- Single-pass double-buffered IOSurface CALayer bridge  -*- objc -*-

   Keeps `egfx' 100% pure Metal (zero OpenGL / CAOpenGLLayer in egfx) while
   giving `libmpv' single-pass, zero-copy VideoToolbox hardware playback on
   macOS with minimal CPU and GPU usage:

   1. Loads CGL / OpenGL symbols dynamically via `dlopen' inside this module
      only (zero link-time OpenGL.framework dependency) and creates a private
      offscreen OpenGL 3.2 Core context.
   2. Maintains a ping-pong pair of GPU-resident `IOSurfaceRef' (BGRA8) FBOs
      (`CGLTexImageIOSurface2D`) so WindowServer scans out buffer A while
      libmpv renders the next frame into buffer B with zero synchronization
      stalls and zero tearing.
   3. Presents directly by assigning `videoLayer.contents = (__bridge id)iosurf`
      on a child `CALayer` attached to `egfx''s host layer — ZERO Metal
      command queue, ZERO `CAMetalDrawable`, ZERO second full-screen shader
      copy pass, and ZERO CPU pixel work.
   4. Returns immediately with zero GPU work whenever `libmpv` has no new
      video frame (`!(flags & MPV_RENDER_UPDATE_FRAME)`).

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "etaf-video-mpv-internal.h"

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
} etaf_cgl_api_t;

static etaf_cgl_api_t g_cgl;
static dispatch_once_t g_cgl_once;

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
   Double-buffered IOSurface + direct CoreAnimation CALayer presenter
   ------------------------------------------------------------------------- */

struct etaf_mpv_macos_gpu {
	const etaf_mpv_api *api;
	mpv_render_context *mpv_rc;
	etaf_cgl_ctx_t cgl;
	etaf_gluint_t fbo[2];
	etaf_gluint_t gl_tex[2];
	IOSurfaceRef iosurf[2];
	CFTypeRef host_layer_ref;
	CFTypeRef video_layer_ref;
	int cur_slot;
	int surf_w;
	int surf_h;
	bool has_frame;
};

static void
etaf_mpv_macos_release_surfaces (etaf_mpv_macos_gpu_t *g)
{
	if (!g)
		return;
	if (g->video_layer_ref) {
		CALayer *vl = (__bridge CALayer *) g->video_layer_ref;
		etaf_macos_on_main(^{
			[CATransaction begin];
			[CATransaction setDisableActions:YES];
			vl.contents = nil;
			[CATransaction commit];
		});
	}
	if (g->cgl) {
		etaf_cgl_ctx_t prev = g_cgl.CGLGetCurrentContext();
		g_cgl.CGLSetCurrentContext(g->cgl);
		for (int i = 0; i < 2; i++) {
			if (g->fbo[i]) {
				g_cgl.glDeleteFramebuffers(1, &g->fbo[i]);
				g->fbo[i] = 0;
			}
			if (g->gl_tex[i]) {
				g_cgl.glDeleteTextures(1, &g->gl_tex[i]);
				g->gl_tex[i] = 0;
			}
		}
		g_cgl.CGLSetCurrentContext(prev);
	}
	for (int i = 0; i < 2; i++) {
		if (g->iosurf[i]) {
			CFRelease(g->iosurf[i]);
			g->iosurf[i] = NULL;
		}
	}
	g->surf_w = 0;
	g->surf_h = 0;
	g->cur_slot = 0;
}

static bool
etaf_mpv_macos_alloc_slot (etaf_mpv_macos_gpu_t *g, int idx, int w, int h)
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
		g->cgl, ETAF_GL_TEXTURE_RECTANGLE, ETAF_GL_RGBA, w, h,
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

	g->iosurf[idx] = surf;
	g->gl_tex[idx] = tex;
	g->fbo[idx] = fbo;
	return true;
}

static bool
etaf_mpv_macos_ensure_surfaces (etaf_mpv_macos_gpu_t *g, int w, int h)
{
	if (!g || w <= 0 || h <= 0)
		return false;
	if (g->iosurf[0] && g->iosurf[1] && g->fbo[0] && g->fbo[1]
	    && g->surf_w == w && g->surf_h == h)
		return true;

	etaf_mpv_macos_release_surfaces(g);

	etaf_cgl_ctx_t prev = g_cgl.CGLGetCurrentContext();
	g_cgl.CGLSetCurrentContext(g->cgl);
	bool ok = etaf_mpv_macos_alloc_slot(g, 0, w, h)
		&& etaf_mpv_macos_alloc_slot(g, 1, w, h);
	g_cgl.CGLSetCurrentContext(prev);
	if (!ok) {
		etaf_mpv_macos_release_surfaces(g);
		return false;
	}
	g->surf_w = w;
	g->surf_h = h;
	g->cur_slot = 0;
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
		g->api = api;
		g->cgl = cgl;
		g->host_layer_ref = CFBridgingRetain(host_layer);

		CALayer *vl = [CALayer layer];
		g->video_layer_ref = CFBridgingRetain(vl);
		etaf_macos_on_main(^{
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
	if (!g || !g->mpv_rc || !g->cgl)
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
		bool resized = (g->surf_w != phys_w || g->surf_h != phys_h);

		/* Do ZERO GPU work when libmpv has no new video frame and size is unchanged. */
		bool need_render = (flags & ETAF_MPV_RENDER_UPDATE_FRAME) != 0
			|| !g->has_frame || resized;
		if (!need_render) {
			if (host_layer && vl) {
				etaf_macos_on_main(^{
					CGRect hb = host_layer.bounds;
					CGRect vf = vl.frame;
					if (vf.origin.x != hb.origin.x || vf.origin.y != hb.origin.y
					    || vf.size.width != hb.size.width || vf.size.height != hb.size.height) {
						[CATransaction begin];
						[CATransaction setDisableActions:YES];
						vl.frame = hb;
						[CATransaction commit];
					}
				});
			}
			return false;
		}

		if (!etaf_mpv_macos_ensure_surfaces(g, phys_w, phys_h))
			return false;

		int next = 1 - g->cur_slot;
		etaf_cgl_ctx_t prev = g_cgl.CGLGetCurrentContext();
		g_cgl.CGLSetCurrentContext(g->cgl);
		etaf_mpv_opengl_fbo fbo = {
			.fbo = (int) g->fbo[next],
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
		if (rc >= 0) {
			g_cgl.glFlush();
			g->api->render_context_report_swap(g->mpv_rc);
			g->cur_slot = next;
			g->has_frame = true;
			if (out_swapped)
				*out_swapped = true;
		}
		g_cgl.CGLSetCurrentContext(prev);

		if (rc >= 0 && vl && g->iosurf[g->cur_slot]) {
			IOSurfaceRef surf = g->iosurf[g->cur_slot];
			CFRetain(surf);
			etaf_macos_on_main(^{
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
				vl.contents = (__bridge id) surf;
				[CATransaction commit];
				CFRelease(surf);
			});
			return true;
		}
		return false;
	}
}

bool
etaf_mpv_macos_gpu_grab_rgba (etaf_mpv_macos_gpu_t *g, int w, int h, uint8_t *dst_rgba)
{
	if (!g || !g->has_frame || !dst_rgba || w <= 0 || h <= 0)
		return false;
	IOSurfaceRef surf = g->iosurf[g->cur_slot];
	if (!surf)
		return false;
	if (IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL) != kIOReturnSuccess)
		return false;
	const uint8_t *base = (const uint8_t *) IOSurfaceGetBaseAddress(surf);
	int sw = (int) IOSurfaceGetWidth(surf);
	int sh = (int) IOSurfaceGetHeight(surf);
	size_t bpr = IOSurfaceGetBytesPerRow(surf);
	bool ok = false;
	if (base && sw > 0 && sh > 0) {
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
	return ok;
}

void
etaf_mpv_macos_gpu_destroy (etaf_mpv_macos_gpu_t *g)
{
	if (!g)
		return;
	@autoreleasepool {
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
	free(g);
}
