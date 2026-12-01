/* egfx_text_linux.c --- Runtime dlopen Pango/Cairo & GdkPixbuf provider  -*- c-file-style: "linux" -*-

   Zero build-time -dev dependencies: resolves libpangocairo, libpango, libcairo,
   libgobject, and libgdk_pixbuf at runtime via dlopen so a single portable .so
   works across Linux distributions and degrades cleanly on headless servers.

   Supports:
   - Comma-separated Emacs font stacks ("Primary, Fallback@scale") with full
     Fontconfig CJK & color Emoji fallback
   - Exact baseline metrics (ascent / descent / width / height) matching macOS
   - Crisp grayscale antialiasing + full-color Noto Emoji auto-detection
   - PNG/JPEG/WebP/GIF/TIFF/SVG image decoding with EXIF orientation and
     EGFX_IMAGE_MAX_DIM downsampling (plus Cairo PNG fallback when GdkPixbuf
     is unavailable)

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#define _GNU_SOURCE
#include "egfx_providers_internal.h"

#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

enum {
	LX_PANGO_SCALE            = 1024,
	LX_PANGO_WEIGHT_NORMAL    = 400,
	LX_PANGO_WEIGHT_SEMIBOLD  = 600,
	LX_PANGO_WEIGHT_BOLD      = 700,
	LX_PANGO_STYLE_NORMAL     = 0,
	LX_PANGO_STYLE_ITALIC     = 2,
	LX_CAIRO_FORMAT_ARGB32    = 0,
	LX_CAIRO_STATUS_SUCCESS   = 0,
	LX_CAIRO_ANTIALIAS_GRAY   = 2,
	LX_CAIRO_HINT_STYLE_SLIGHT = 2,
	LX_CAIRO_HINT_METRICS_OFF = 1
};

typedef struct {
	int x, y, width, height;
} lx_pango_rect_t;

typedef struct {
	bool loaded;
	bool has_text;
	bool has_pixbuf;
	bool has_cairo_png;

	void *lib_pangocairo;
	void *lib_pango;
	void *lib_cairo;
	void *lib_gobject;
	void *lib_glib;
	void *lib_pixbuf;

	/* Shared offscreen measurement context (guarded by g_lx_media_mu). */
	void *measure_fontmap;
	void *measure_ctx;
	void *font_opts;

	/* Pango + Cairo */
	void *(*pango_cairo_font_map_new)(void);
	void *(*pango_font_map_create_context)(void *);
	void  (*pango_cairo_context_set_resolution)(void *, double);
	void  (*pango_cairo_context_set_font_options)(void *, const void *);
	void  (*pango_context_set_round_glyph_positions)(void *, int);
	void *(*pango_layout_new)(void *);
	void *(*pango_layout_get_context)(void *);
	void *(*pango_cairo_create_layout)(void *);
	void  (*pango_cairo_update_layout)(void *, void *);
	void  (*pango_cairo_show_layout)(void *, void *);
	void *(*pango_font_description_new)(void);
	void  (*pango_font_description_set_family)(void *, const char *);
	void  (*pango_font_description_set_absolute_size)(void *, double);
	void  (*pango_font_description_set_weight)(void *, int);
	void  (*pango_font_description_set_style)(void *, int);
	void  (*pango_font_description_free)(void *);
	void  (*pango_layout_set_font_description)(void *, const void *);
	void  (*pango_layout_set_text)(void *, const char *, int);
	void  (*pango_layout_get_extents)(void *, lx_pango_rect_t *, lx_pango_rect_t *);
	int   (*pango_layout_get_baseline)(void *);

	void *(*cairo_image_surface_create)(int, int, int);
	void *(*cairo_image_surface_create_from_png)(const char *);
	unsigned char *(*cairo_image_surface_get_data)(void *);
	int   (*cairo_image_surface_get_stride)(void *);
	int   (*cairo_image_surface_get_width)(void *);
	int   (*cairo_image_surface_get_height)(void *);
	int   (*cairo_surface_status)(void *);
	void  (*cairo_surface_flush)(void *);
	void  (*cairo_surface_destroy)(void *);
	void *(*cairo_create)(void *);
	void  (*cairo_destroy)(void *);
	void  (*cairo_set_source_rgba)(void *, double, double, double, double);
	void  (*cairo_set_source_surface)(void *, void *, double, double);
	void  (*cairo_scale)(void *, double, double);
	void  (*cairo_paint)(void *);
	void  (*cairo_move_to)(void *, double, double);
	void  (*cairo_rectangle)(void *, double, double, double, double);
	void  (*cairo_fill)(void *);
	void  (*cairo_set_font_options)(void *, const void *);
	void *(*cairo_font_options_create)(void);
	void  (*cairo_font_options_set_antialias)(void *, int);
	void  (*cairo_font_options_set_hint_style)(void *, int);
	void  (*cairo_font_options_set_hint_metrics)(void *, int);
	void  (*cairo_font_options_destroy)(void *);
	void  (*g_object_unref)(void *);
	void  (*g_error_free)(void *);

	/* GdkPixbuf */
	void *(*gdk_pixbuf_get_file_info)(const char *, int *, int *);
	void *(*gdk_pixbuf_new_from_file)(const char *, void **);
	void *(*gdk_pixbuf_new_from_file_at_scale)(const char *, int, int, int, void **);
	void *(*gdk_pixbuf_apply_embedded_orientation)(void *);
	int   (*gdk_pixbuf_get_width)(const void *);
	int   (*gdk_pixbuf_get_height)(const void *);
	int   (*gdk_pixbuf_get_rowstride)(const void *);
	int   (*gdk_pixbuf_get_n_channels)(const void *);
	int   (*gdk_pixbuf_get_has_alpha)(const void *);
	unsigned char *(*gdk_pixbuf_get_pixels)(const void *);
} lx_media_t;

static pthread_mutex_t g_lx_media_mu = PTHREAD_MUTEX_INITIALIZER;
static lx_media_t g_lxm;

static bool
lx_is_little_endian (void)
{
	const uint32_t x = 1u;
	return *((const uint8_t *) &x) == 1u;
}

static void *
lx_dlopen_any (const char *const *names)
{
	for (int i = 0; names[i]; i++) {
		void *h = dlopen(names[i], RTLD_LAZY | RTLD_LOCAL);
		if (h)
			return h;
	}
	return NULL;
}

static void
lx_media_init_locked (void)
{
	if (g_lxm.loaded)
		return;
	g_lxm.loaded = true;

	static const char *const pc_n[]  = { "libpangocairo-1.0.so.0", "libpangocairo-1.0.so", NULL };
	static const char *const pa_n[]  = { "libpango-1.0.so.0", "libpango-1.0.so", NULL };
	static const char *const ca_n[]  = { "libcairo.so.2", "libcairo.so", NULL };
	static const char *const go_n[]  = { "libgobject-2.0.so.0", "libgobject-2.0.so", NULL };
	static const char *const gl_n[]  = { "libglib-2.0.so.0", "libglib-2.0.so", NULL };
	static const char *const pb_n[]  = { "libgdk_pixbuf-2.0.so.0", "libgdk_pixbuf-2.0.so", NULL };

	g_lxm.lib_pangocairo = lx_dlopen_any(pc_n);
	g_lxm.lib_pango      = lx_dlopen_any(pa_n);
	g_lxm.lib_cairo      = lx_dlopen_any(ca_n);
	g_lxm.lib_gobject    = lx_dlopen_any(go_n);
	g_lxm.lib_glib       = lx_dlopen_any(gl_n);
	g_lxm.lib_pixbuf     = lx_dlopen_any(pb_n);

#define LSYM(lib, f, n) do { if (lib) *(void **) (&g_lxm.f) = dlsym((lib), (n)); } while (0)
	LSYM(g_lxm.lib_pangocairo, pango_cairo_font_map_new, "pango_cairo_font_map_new");
	LSYM(g_lxm.lib_pangocairo, pango_cairo_context_set_resolution, "pango_cairo_context_set_resolution");
	LSYM(g_lxm.lib_pangocairo, pango_cairo_context_set_font_options, "pango_cairo_context_set_font_options");
	LSYM(g_lxm.lib_pangocairo, pango_cairo_create_layout, "pango_cairo_create_layout");
	LSYM(g_lxm.lib_pangocairo, pango_cairo_update_layout, "pango_cairo_update_layout");
	LSYM(g_lxm.lib_pangocairo, pango_cairo_show_layout, "pango_cairo_show_layout");

	LSYM(g_lxm.lib_pango, pango_font_map_create_context, "pango_font_map_create_context");
	LSYM(g_lxm.lib_pango, pango_context_set_round_glyph_positions, "pango_context_set_round_glyph_positions");
	LSYM(g_lxm.lib_pango, pango_layout_new, "pango_layout_new");
	LSYM(g_lxm.lib_pango, pango_layout_get_context, "pango_layout_get_context");
	LSYM(g_lxm.lib_pango, pango_font_description_new, "pango_font_description_new");
	LSYM(g_lxm.lib_pango, pango_font_description_set_family, "pango_font_description_set_family");
	LSYM(g_lxm.lib_pango, pango_font_description_set_absolute_size, "pango_font_description_set_absolute_size");
	LSYM(g_lxm.lib_pango, pango_font_description_set_weight, "pango_font_description_set_weight");
	LSYM(g_lxm.lib_pango, pango_font_description_set_style, "pango_font_description_set_style");
	LSYM(g_lxm.lib_pango, pango_font_description_free, "pango_font_description_free");
	LSYM(g_lxm.lib_pango, pango_layout_set_font_description, "pango_layout_set_font_description");
	LSYM(g_lxm.lib_pango, pango_layout_set_text, "pango_layout_set_text");
	LSYM(g_lxm.lib_pango, pango_layout_get_extents, "pango_layout_get_extents");
	LSYM(g_lxm.lib_pango, pango_layout_get_baseline, "pango_layout_get_baseline");

	LSYM(g_lxm.lib_cairo, cairo_image_surface_create, "cairo_image_surface_create");
	LSYM(g_lxm.lib_cairo, cairo_image_surface_create_from_png, "cairo_image_surface_create_from_png");
	LSYM(g_lxm.lib_cairo, cairo_image_surface_get_data, "cairo_image_surface_get_data");
	LSYM(g_lxm.lib_cairo, cairo_image_surface_get_stride, "cairo_image_surface_get_stride");
	LSYM(g_lxm.lib_cairo, cairo_image_surface_get_width, "cairo_image_surface_get_width");
	LSYM(g_lxm.lib_cairo, cairo_image_surface_get_height, "cairo_image_surface_get_height");
	LSYM(g_lxm.lib_cairo, cairo_surface_status, "cairo_surface_status");
	LSYM(g_lxm.lib_cairo, cairo_surface_flush, "cairo_surface_flush");
	LSYM(g_lxm.lib_cairo, cairo_surface_destroy, "cairo_surface_destroy");
	LSYM(g_lxm.lib_cairo, cairo_create, "cairo_create");
	LSYM(g_lxm.lib_cairo, cairo_destroy, "cairo_destroy");
	LSYM(g_lxm.lib_cairo, cairo_set_source_rgba, "cairo_set_source_rgba");
	LSYM(g_lxm.lib_cairo, cairo_set_source_surface, "cairo_set_source_surface");
	LSYM(g_lxm.lib_cairo, cairo_scale, "cairo_scale");
	LSYM(g_lxm.lib_cairo, cairo_paint, "cairo_paint");
	LSYM(g_lxm.lib_cairo, cairo_move_to, "cairo_move_to");
	LSYM(g_lxm.lib_cairo, cairo_rectangle, "cairo_rectangle");
	LSYM(g_lxm.lib_cairo, cairo_fill, "cairo_fill");
	LSYM(g_lxm.lib_cairo, cairo_set_font_options, "cairo_set_font_options");
	LSYM(g_lxm.lib_cairo, cairo_font_options_create, "cairo_font_options_create");
	LSYM(g_lxm.lib_cairo, cairo_font_options_set_antialias, "cairo_font_options_set_antialias");
	LSYM(g_lxm.lib_cairo, cairo_font_options_set_hint_style, "cairo_font_options_set_hint_style");
	LSYM(g_lxm.lib_cairo, cairo_font_options_set_hint_metrics, "cairo_font_options_set_hint_metrics");
	LSYM(g_lxm.lib_cairo, cairo_font_options_destroy, "cairo_font_options_destroy");

	LSYM(g_lxm.lib_gobject, g_object_unref, "g_object_unref");
	LSYM(g_lxm.lib_glib, g_error_free, "g_error_free");

	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_file_info, "gdk_pixbuf_get_file_info");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_new_from_file, "gdk_pixbuf_new_from_file");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_new_from_file_at_scale, "gdk_pixbuf_new_from_file_at_scale");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_apply_embedded_orientation, "gdk_pixbuf_apply_embedded_orientation");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_width, "gdk_pixbuf_get_width");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_height, "gdk_pixbuf_get_height");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_rowstride, "gdk_pixbuf_get_rowstride");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_n_channels, "gdk_pixbuf_get_n_channels");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_has_alpha, "gdk_pixbuf_get_has_alpha");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_pixels, "gdk_pixbuf_get_pixels");
#undef LSYM

	if (g_lxm.pango_cairo_font_map_new && g_lxm.pango_font_map_create_context &&
	    g_lxm.pango_layout_new && g_lxm.pango_cairo_create_layout &&
	    g_lxm.pango_cairo_show_layout && g_lxm.pango_font_description_new &&
	    g_lxm.pango_font_description_set_family &&
	    g_lxm.pango_font_description_set_absolute_size &&
	    g_lxm.pango_font_description_set_weight &&
	    g_lxm.pango_font_description_set_style &&
	    g_lxm.pango_font_description_free &&
	    g_lxm.pango_layout_set_font_description &&
	    g_lxm.pango_layout_set_text && g_lxm.pango_layout_get_extents &&
	    g_lxm.cairo_image_surface_create && g_lxm.cairo_image_surface_get_data &&
	    g_lxm.cairo_image_surface_get_stride && g_lxm.cairo_surface_flush &&
	    g_lxm.cairo_surface_destroy && g_lxm.cairo_create && g_lxm.cairo_destroy &&
	    g_lxm.cairo_set_source_rgba && g_lxm.cairo_move_to &&
	    g_lxm.cairo_rectangle && g_lxm.cairo_fill && g_lxm.g_object_unref) {
		g_lxm.measure_fontmap = g_lxm.pango_cairo_font_map_new();
		if (g_lxm.measure_fontmap)
			g_lxm.measure_ctx = g_lxm.pango_font_map_create_context(g_lxm.measure_fontmap);
		if (g_lxm.measure_ctx) {
			if (g_lxm.pango_cairo_context_set_resolution)
				g_lxm.pango_cairo_context_set_resolution(g_lxm.measure_ctx, 96.0);
			if (g_lxm.pango_context_set_round_glyph_positions)
				g_lxm.pango_context_set_round_glyph_positions(g_lxm.measure_ctx, 0);
			if (g_lxm.cairo_font_options_create) {
				g_lxm.font_opts = g_lxm.cairo_font_options_create();
				if (g_lxm.font_opts) {
					if (g_lxm.cairo_font_options_set_antialias)
						g_lxm.cairo_font_options_set_antialias(
							g_lxm.font_opts, LX_CAIRO_ANTIALIAS_GRAY);
					if (g_lxm.cairo_font_options_set_hint_style)
						g_lxm.cairo_font_options_set_hint_style(
							g_lxm.font_opts, LX_CAIRO_HINT_STYLE_SLIGHT);
					if (g_lxm.cairo_font_options_set_hint_metrics)
						g_lxm.cairo_font_options_set_hint_metrics(
							g_lxm.font_opts, LX_CAIRO_HINT_METRICS_OFF);
					if (g_lxm.pango_cairo_context_set_font_options)
						g_lxm.pango_cairo_context_set_font_options(
							g_lxm.measure_ctx, g_lxm.font_opts);
				}
			}
			g_lxm.has_text = true;
		}
	}

	g_lxm.has_pixbuf = (g_lxm.gdk_pixbuf_new_from_file &&
	                    g_lxm.gdk_pixbuf_get_width &&
	                    g_lxm.gdk_pixbuf_get_height &&
	                    g_lxm.gdk_pixbuf_get_rowstride &&
	                    g_lxm.gdk_pixbuf_get_n_channels &&
	                    g_lxm.gdk_pixbuf_get_pixels &&
	                    g_lxm.g_object_unref);

	g_lxm.has_cairo_png = (g_lxm.cairo_image_surface_create_from_png &&
	                       g_lxm.cairo_surface_status &&
	                       g_lxm.cairo_image_surface_get_width &&
	                       g_lxm.cairo_image_surface_get_height &&
	                       g_lxm.cairo_image_surface_get_stride &&
	                       g_lxm.cairo_image_surface_get_data &&
	                       g_lxm.cairo_surface_destroy);
}

static void *
lx_make_font_desc (const char *family, float size_px, uint32_t flags)
{
	float sz = size_px > 4.0f ? size_px : 4.0f;
	egfx_font_entry_t stack[EGFX_FONT_STACK_MAX];
	int nstack = egfx_font_stack_parse(family, stack, EGFX_FONT_STACK_MAX);
	float primary_scale = (nstack > 0) ? stack[0].scale : 1.0f;

	char fam_buf[512];
	fam_buf[0] = '\0';
	size_t used = 0;
	for (int i = 0; i < nstack; i++) {
		const char *mapped = stack[i].name;
		if (egfx_font_is_mono_alias(mapped))
			mapped = "monospace";
		else if (egfx_font_is_sans_alias(mapped))
			mapped = "sans-serif";
		size_t mlen = strlen(mapped);
		if (used + mlen + 3 >= sizeof(fam_buf))
			break;
		if (used > 0) {
			fam_buf[used++] = ',';
			fam_buf[used++] = ' ';
		}
		memcpy(fam_buf + used, mapped, mlen);
		used += mlen;
		fam_buf[used] = '\0';
	}
	if (!fam_buf[0])
		strcpy(fam_buf, "sans-serif");

	void *desc = g_lxm.pango_font_description_new();
	if (!desc)
		return NULL;
	g_lxm.pango_font_description_set_family(desc, fam_buf);
	g_lxm.pango_font_description_set_absolute_size(
		desc, (double) (sz * primary_scale) * (double) LX_PANGO_SCALE);
	int weight = LX_PANGO_WEIGHT_NORMAL;
	if (flags & EGFX_TEXT_BOLD)
		weight = LX_PANGO_WEIGHT_BOLD;
	else if (flags & EGFX_TEXT_SEMIBOLD)
		weight = LX_PANGO_WEIGHT_SEMIBOLD;
	g_lxm.pango_font_description_set_weight(desc, weight);
	g_lxm.pango_font_description_set_style(
		desc, (flags & EGFX_TEXT_ITALIC) ? LX_PANGO_STYLE_ITALIC : LX_PANGO_STYLE_NORMAL);
	return desc;
}

bool
egfx_text_measure (const char *utf8, float size_px, const char *family,
                   uint32_t flags, float *out_w, float *out_h,
                   float *out_ascent, float *out_descent)
{
	if (!utf8 || !utf8[0]) {
		if (out_w) *out_w = 0.0f;
		if (out_h) *out_h = size_px > 4.0f ? size_px * 1.25f : 5.0f;
		if (out_ascent) *out_ascent = size_px * 0.95f;
		if (out_descent) *out_descent = size_px * 0.30f;
		return true;
	}

	pthread_mutex_lock(&g_lx_media_mu);
	lx_media_init_locked();
	if (!g_lxm.has_text) {
		pthread_mutex_unlock(&g_lx_media_mu);
		return false;
	}

	void *layout = g_lxm.pango_layout_new(g_lxm.measure_ctx);
	void *desc = lx_make_font_desc(family, size_px, flags);
	if (!layout || !desc) {
		if (desc) g_lxm.pango_font_description_free(desc);
		if (layout) g_lxm.g_object_unref(layout);
		pthread_mutex_unlock(&g_lx_media_mu);
		return false;
	}

	g_lxm.pango_layout_set_font_description(layout, desc);
	g_lxm.pango_layout_set_text(layout, utf8, -1);

	lx_pango_rect_t ink = { 0, 0, 0, 0 };
	lx_pango_rect_t log = { 0, 0, 0, 0 };
	g_lxm.pango_layout_get_extents(layout, &ink, &log);
	double w = (double) log.width / (double) LX_PANGO_SCALE;
	double h = (double) log.height / (double) LX_PANGO_SCALE;
	double asc = g_lxm.pango_layout_get_baseline
		? ((double) g_lxm.pango_layout_get_baseline(layout) / (double) LX_PANGO_SCALE)
		: (h * 0.80);
	double dsc = h > asc ? (h - asc) : 0.0;

	g_lxm.pango_font_description_free(desc);
	g_lxm.g_object_unref(layout);
	pthread_mutex_unlock(&g_lx_media_mu);

	if (out_w) *out_w = (float) (w > 0.0 ? w : 0.0);
	if (out_h) *out_h = (float) (h > 0.0 ? h : size_px);
	if (out_ascent) *out_ascent = (float) asc;
	if (out_descent) *out_descent = (float) dsc;
	return true;
}

bool
egfx_text_rasterize_ex (const char *utf8, float size_px, const char *family,
                        uint32_t flags, uint8_t **out_rgba,
                        int *out_w, int *out_h, bool *out_is_color)
{
	if (!utf8 || !utf8[0] || !out_rgba || !out_w || !out_h)
		return false;
	if (out_is_color) *out_is_color = false;

	pthread_mutex_lock(&g_lx_media_mu);
	lx_media_init_locked();
	if (!g_lxm.has_text) {
		pthread_mutex_unlock(&g_lx_media_mu);
		return false;
	}

	void *desc = lx_make_font_desc(family, size_px, flags);
	void *mlayout = desc ? g_lxm.pango_layout_new(g_lxm.measure_ctx) : NULL;
	if (!desc || !mlayout) {
		if (desc) g_lxm.pango_font_description_free(desc);
		if (mlayout) g_lxm.g_object_unref(mlayout);
		pthread_mutex_unlock(&g_lx_media_mu);
		return false;
	}

	g_lxm.pango_layout_set_font_description(mlayout, desc);
	g_lxm.pango_layout_set_text(mlayout, utf8, -1);

	lx_pango_rect_t ink = { 0, 0, 0, 0 };
	lx_pango_rect_t log = { 0, 0, 0, 0 };
	g_lxm.pango_layout_get_extents(mlayout, &ink, &log);
	double typo_w = (double) log.width / (double) LX_PANGO_SCALE;
	double typo_h = (double) log.height / (double) LX_PANGO_SCALE;
	double ink_left = (double) ink.x / (double) LX_PANGO_SCALE;
	double ink_right = (double) (ink.x + ink.width) / (double) LX_PANGO_SCALE;
	double left_extra = ink_left < 0.0 ? -ink_left : 0.0;
	double asc = g_lxm.pango_layout_get_baseline
		? ((double) g_lxm.pango_layout_get_baseline(mlayout) / (double) LX_PANGO_SCALE)
		: (typo_h * 0.80);
	double dsc = typo_h > asc ? (typo_h - asc) : 0.0;
	g_lxm.g_object_unref(mlayout);

	const double pad = 2.0;
	double max_w = typo_w > ink_right ? typo_w : ink_right;
	int w = (int) ceil(left_extra + max_w + pad * 2.0);
	int h = (int) ceil(typo_h + pad * 2.0);
	if (w < 1) w = 1;
	if (h < 1) h = 1;
	if (w > 2044) w = 2044;
	if (h > 512) h = 512;

	void *surf = g_lxm.cairo_image_surface_create(LX_CAIRO_FORMAT_ARGB32, w, h);
	void *cr = surf ? g_lxm.cairo_create(surf) : NULL;
	if (cr && g_lxm.font_opts && g_lxm.cairo_set_font_options)
		g_lxm.cairo_set_font_options(cr, g_lxm.font_opts);
	void *layout = cr ? g_lxm.pango_cairo_create_layout(cr) : NULL;
	if (!surf || !cr || !layout) {
		if (layout) g_lxm.g_object_unref(layout);
		if (cr) g_lxm.cairo_destroy(cr);
		if (surf) g_lxm.cairo_surface_destroy(surf);
		g_lxm.pango_font_description_free(desc);
		pthread_mutex_unlock(&g_lx_media_mu);
		return false;
	}

	/* Keep rasterization PangoContext identical to measure_ctx so hinted/rounded
	   glyph advances never exceed the measured surface width on long lines. */
	if (g_lxm.pango_layout_get_context) {
		void *lctx = g_lxm.pango_layout_get_context(layout);
		if (lctx) {
			if (g_lxm.pango_cairo_context_set_resolution)
				g_lxm.pango_cairo_context_set_resolution(lctx, 96.0);
			if (g_lxm.pango_context_set_round_glyph_positions)
				g_lxm.pango_context_set_round_glyph_positions(lctx, 0);
			if (g_lxm.font_opts && g_lxm.pango_cairo_context_set_font_options)
				g_lxm.pango_cairo_context_set_font_options(lctx, g_lxm.font_opts);
		}
	}
	g_lxm.pango_layout_set_font_description(layout, desc);
	g_lxm.pango_layout_set_text(layout, utf8, -1);
	if (g_lxm.pango_cairo_update_layout)
		g_lxm.pango_cairo_update_layout(cr, layout);

	g_lxm.cairo_set_source_rgba(cr, 1.0, 1.0, 1.0, 1.0);
	g_lxm.cairo_move_to(cr, pad + left_extra, pad);
	g_lxm.pango_cairo_show_layout(cr, layout);

	double thick = size_px >= 24.0f ? 2.0 : 1.0;
	if (flags & EGFX_TEXT_UNDERLINE) {
		double uy = pad + asc + fmax(1.5, dsc * 0.45);
		if (uy + thick > (double) h) uy = fmax(0.0, (double) h - thick);
		g_lxm.cairo_rectangle(cr, pad + left_extra, uy, typo_w, thick);
		g_lxm.cairo_fill(cr);
	}
	if (flags & EGFX_TEXT_STRIKE) {
		double sy = pad + asc - asc * 0.34;
		g_lxm.cairo_rectangle(cr, pad + left_extra, sy, typo_w, thick);
		g_lxm.cairo_fill(cr);
	}

	g_lxm.cairo_surface_flush(surf);
	unsigned char *src = g_lxm.cairo_image_surface_get_data(surf);
	int stride = g_lxm.cairo_image_surface_get_stride(surf);
	uint8_t *buf = src ? malloc((size_t) w * (size_t) h * 4u) : NULL;
	if (buf) {
		for (int row = 0; row < h; row++)
			memcpy(buf + (size_t) row * (size_t) w * 4u,
			       src + (size_t) row * (size_t) stride,
			       (size_t) w * 4u);
	}

	g_lxm.g_object_unref(layout);
	g_lxm.cairo_destroy(cr);
	g_lxm.cairo_surface_destroy(surf);
	g_lxm.pango_font_description_free(desc);
	pthread_mutex_unlock(&g_lx_media_mu);

	if (!buf)
		return false;

	egfx_text_finalize_pixels(buf, w, h, lx_is_little_endian(), true, out_is_color);
	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	return true;
}

static bool
lx_decode_pixbuf_locked (const char *path, uint8_t **out_rgba, int *out_w, int *out_h)
{
	if (!g_lxm.has_pixbuf)
		return false;

	int src_w = 0, src_h = 0;
	void *pb = NULL;
	void *err = NULL;
	if (g_lxm.gdk_pixbuf_get_file_info &&
	    g_lxm.gdk_pixbuf_new_from_file_at_scale &&
	    g_lxm.gdk_pixbuf_get_file_info(path, &src_w, &src_h) != NULL &&
	    (src_w > EGFX_IMAGE_MAX_DIM || src_h > EGFX_IMAGE_MAX_DIM)) {
		int fit_w = 0, fit_h = 0;
		egfx_image_fit_bounds(src_w, src_h, EGFX_IMAGE_MAX_DIM, &fit_w, &fit_h);
		pb = g_lxm.gdk_pixbuf_new_from_file_at_scale(path, fit_w, fit_h, 1, &err);
	} else {
		pb = g_lxm.gdk_pixbuf_new_from_file(path, &err);
	}
	if (err && g_lxm.g_error_free)
		g_lxm.g_error_free(err);
	if (!pb)
		return false;

	if (g_lxm.gdk_pixbuf_apply_embedded_orientation) {
		void *oriented = g_lxm.gdk_pixbuf_apply_embedded_orientation(pb);
		if (oriented) {
			g_lxm.g_object_unref(pb);
			pb = oriented;
		}
	}

	int w = g_lxm.gdk_pixbuf_get_width(pb);
	int h = g_lxm.gdk_pixbuf_get_height(pb);
	int stride = g_lxm.gdk_pixbuf_get_rowstride(pb);
	int nch = g_lxm.gdk_pixbuf_get_n_channels(pb);
	unsigned char *pixels = g_lxm.gdk_pixbuf_get_pixels(pb);

	if (w <= 0 || h <= 0 || w > EGFX_IMAGE_HARD_LIMIT || h > EGFX_IMAGE_HARD_LIMIT ||
	    !pixels || (nch != 3 && nch != 4)) {
		g_lxm.g_object_unref(pb);
		return false;
	}

	uint8_t *buf = malloc((size_t) w * (size_t) h * 4u);
	if (!buf) {
		g_lxm.g_object_unref(pb);
		return false;
	}
	for (int y = 0; y < h; y++) {
		const uint8_t *row = pixels + (size_t) y * (size_t) stride;
		uint8_t *dst = buf + (size_t) y * (size_t) w * 4u;
		if (nch == 4) {
			memcpy(dst, row, (size_t) w * 4u);
		} else {
			for (int x = 0; x < w; x++) {
				dst[x * 4 + 0] = row[x * 3 + 0];
				dst[x * 4 + 1] = row[x * 3 + 1];
				dst[x * 4 + 2] = row[x * 3 + 2];
				dst[x * 4 + 3] = 255u;
			}
		}
	}
	g_lxm.g_object_unref(pb);

	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	return true;
}

static bool
lx_decode_cairo_png_locked (const char *path, uint8_t **out_rgba, int *out_w, int *out_h)
{
	if (!g_lxm.has_cairo_png)
		return false;
	void *surf = g_lxm.cairo_image_surface_create_from_png(path);
	if (!surf)
		return false;
	if (g_lxm.cairo_surface_status(surf) != LX_CAIRO_STATUS_SUCCESS) {
		g_lxm.cairo_surface_destroy(surf);
		return false;
	}
	int src_w = g_lxm.cairo_image_surface_get_width(surf);
	int src_h = g_lxm.cairo_image_surface_get_height(surf);
	if (src_w <= 0 || src_h <= 0) {
		g_lxm.cairo_surface_destroy(surf);
		return false;
	}

	int w = src_w, h = src_h;
	void *target = surf;
	if ((src_w > EGFX_IMAGE_MAX_DIM || src_h > EGFX_IMAGE_MAX_DIM) &&
	    g_lxm.cairo_image_surface_create && g_lxm.cairo_create &&
	    g_lxm.cairo_scale && g_lxm.cairo_set_source_surface && g_lxm.cairo_paint) {
		egfx_image_fit_bounds(src_w, src_h, EGFX_IMAGE_MAX_DIM, &w, &h);
		void *scaled = g_lxm.cairo_image_surface_create(LX_CAIRO_FORMAT_ARGB32, w, h);
		void *cr = scaled ? g_lxm.cairo_create(scaled) : NULL;
		if (scaled && cr) {
			g_lxm.cairo_scale(cr, (double) w / (double) src_w, (double) h / (double) src_h);
			g_lxm.cairo_set_source_surface(cr, surf, 0.0, 0.0);
			g_lxm.cairo_paint(cr);
			g_lxm.cairo_destroy(cr);
			if (g_lxm.cairo_surface_flush)
				g_lxm.cairo_surface_flush(scaled);
			g_lxm.cairo_surface_destroy(surf);
			target = scaled;
		} else {
			if (cr) g_lxm.cairo_destroy(cr);
			if (scaled) g_lxm.cairo_surface_destroy(scaled);
		}
	}

	if (w > EGFX_IMAGE_HARD_LIMIT || h > EGFX_IMAGE_HARD_LIMIT) {
		g_lxm.cairo_surface_destroy(target);
		return false;
	}

	unsigned char *src = g_lxm.cairo_image_surface_get_data(target);
	int stride = g_lxm.cairo_image_surface_get_stride(target);
	uint8_t *buf = src ? malloc((size_t) w * (size_t) h * 4u) : NULL;
	if (buf) {
		for (int y = 0; y < h; y++)
			memcpy(buf + (size_t) y * (size_t) w * 4u,
			       src + (size_t) y * (size_t) stride,
			       (size_t) w * 4u);
	}
	g_lxm.cairo_surface_destroy(target);
	if (!buf)
		return false;

	egfx_rgba_normalize(buf, (size_t) w * (size_t) h, lx_is_little_endian(), true);
	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	return true;
}

bool
egfx_image_load_file (const char *path,
                      uint8_t **out_rgba, int *out_w, int *out_h)
{
	if (!path || !path[0] || !out_rgba || !out_w || !out_h)
		return false;

	pthread_mutex_lock(&g_lx_media_mu);
	lx_media_init_locked();
	bool ok = lx_decode_pixbuf_locked(path, out_rgba, out_w, out_h);
	if (!ok)
		ok = lx_decode_cairo_png_locked(path, out_rgba, out_w, out_h);
	pthread_mutex_unlock(&g_lx_media_mu);
	return ok;
}
