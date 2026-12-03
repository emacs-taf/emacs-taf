/* egfx_platform_common.c --- Shared platform-neutral font & pixel utilities  -*- c-file-style: "linux" -*-

   Pure C11 helpers shared by all OS text/image backends (macOS CoreText/ImageIO,
   Linux Pango/Cairo/GdkPixbuf, Windows DirectWrite/Direct2D/WIC):
   - Comma-separated font stack parsing ("Primary, Fallback@scale")
   - Color-emoji auto-detection and straight-alpha / white-mask normalization
   - Aspect-preserving oversized image downscale calculation

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

static void
egfx_trim_font_segment (const char *start, const char *end,
                        egfx_font_entry_t *out)
{
	out->name[0] = '\0';
	out->scale = 1.0f;
	while (start < end && (*start == ' ' || *start == '\t' || *start == '"' || *start == '\''))
		start++;
	while (end > start && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '"' || end[-1] == '\''))
		end--;
	const char *at = NULL;
	for (const char *p = start; p < end; p++) {
		if (*p == '@')
			at = p;
	}
	const char *name_end = at ? at : end;
	while (name_end > start && (name_end[-1] == ' ' || name_end[-1] == '\t'))
		name_end--;
	size_t len = (size_t) (name_end - start);
	if (len >= sizeof(out->name))
		len = sizeof(out->name) - 1;
	if (len > 0)
		memcpy(out->name, start, len);
	out->name[len] = '\0';
	if (at && at + 1 < end) {
		float sc = strtof(at + 1, NULL);
		if (sc >= 0.25f && sc <= 4.0f)
			out->scale = sc;
	}
}

int
egfx_font_stack_parse (const char *spec, egfx_font_entry_t *out, int cap)
{
	if (!spec || !spec[0] || !out || cap <= 0)
		return 0;
	int count = 0;
	const char *p = spec;
	while (p && *p && count < cap) {
		const char *comma = strchr(p, ',');
		const char *end = comma ? comma : (p + strlen(p));
		egfx_font_entry_t entry;
		egfx_trim_font_segment(p, end, &entry);
		if (entry.name[0])
			out[count++] = entry;
		p = comma ? (comma + 1) : NULL;
	}
	return count;
}

bool
egfx_font_is_mono_alias (const char *name)
{
	return name && (strcmp(name, "mono") == 0 || strcmp(name, "monospace") == 0);
}

bool
egfx_font_is_sans_alias (const char *name)
{
	return name && (strcmp(name, "sans") == 0 ||
	                strcmp(name, "sans-serif") == 0 ||
	                strcmp(name, "system") == 0 ||
	                strcmp(name, "default") == 0);
}

void
egfx_rgba_normalize (uint8_t *buf, size_t pixels, bool is_bgra, bool premul)
{
	if (!buf || pixels == 0)
		return;
	for (size_t i = 0; i < pixels; i++) {
		uint8_t c0 = buf[i * 4u + 0u];
		uint8_t c1 = buf[i * 4u + 1u];
		uint8_t c2 = buf[i * 4u + 2u];
		uint8_t a  = buf[i * 4u + 3u];
		uint8_t r = is_bgra ? c2 : c0;
		uint8_t g = c1;
		uint8_t b = is_bgra ? c0 : c2;
		if (premul && a > 0 && a < 255) {
			uint32_t ur = ((uint32_t) r * 255u) / a;
			uint32_t ug = ((uint32_t) g * 255u) / a;
			uint32_t ub = ((uint32_t) b * 255u) / a;
			r = (uint8_t) (ur > 255u ? 255u : ur);
			g = (uint8_t) (ug > 255u ? 255u : ug);
			b = (uint8_t) (ub > 255u ? 255u : ub);
		}
		buf[i * 4u + 0u] = r;
		buf[i * 4u + 1u] = g;
		buf[i * 4u + 2u] = b;
		buf[i * 4u + 3u] = a;
	}
}

void
egfx_text_finalize_pixels (uint8_t *buf, int w, int h,
                           bool is_bgra, bool premul,
                           bool *out_is_color)
{
	if (!buf || w <= 0 || h <= 0) {
		if (out_is_color) *out_is_color = false;
		return;
	}
	size_t n = (size_t) w * (size_t) h;
	/* Auto-detect full-color emoji glyphs: monochrome glyphs drawn in white
	   satisfy R == G == B, whereas color emoji bitmaps write saturated RGB. */
	bool is_color = false;
	for (size_t i = 0; i < n; i++) {
		uint8_t a = buf[i * 4u + 3u];
		if (a > 8u) {
			int r = buf[i * 4u + (is_bgra ? 2u : 0u)];
			int g = buf[i * 4u + 1u];
			int b = buf[i * 4u + (is_bgra ? 0u : 2u)];
			if (abs(r - g) > 3 || abs(g - b) > 3) {
				is_color = true;
				break;
			}
		}
	}
	if (is_color) {
		egfx_rgba_normalize(buf, n, is_bgra, premul);
	} else {
		/* Crisp white alpha mask so GPU shader tints any color without re-raster. */
		for (size_t i = 0; i < n; i++) {
			uint8_t a = buf[i * 4u + 3u];
			buf[i * 4u + 0u] = 255u;
			buf[i * 4u + 1u] = 255u;
			buf[i * 4u + 2u] = 255u;
			buf[i * 4u + 3u] = a;
		}
	}
	if (out_is_color)
		*out_is_color = is_color;
}

void
egfx_image_fit_bounds (int src_w, int src_h, int max_dim,
                       int *out_w, int *out_h)
{
	if (src_w <= 0 || src_h <= 0) {
		if (out_w) *out_w = 0;
		if (out_h) *out_h = 0;
		return;
	}
	int dw = src_w;
	int dh = src_h;
	if (max_dim > 0 && (src_w > max_dim || src_h > max_dim)) {
		if (src_w >= src_h) {
			dw = max_dim;
			dh = (int) llround((double) src_h * ((double) max_dim / (double) src_w));
		} else {
			dh = max_dim;
			dw = (int) llround((double) src_w * ((double) max_dim / (double) src_h));
		}
		if (dw < 1) dw = 1;
		if (dh < 1) dh = 1;
	}
	if (out_w) *out_w = dw;
	if (out_h) *out_h = dh;
}
