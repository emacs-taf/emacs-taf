/* egfx_text_macos.m --- Native CoreText glyph & ImageIO picture decoders  -*- objc -*-

   Pure CoreText + CoreGraphics + ImageIO (zero AppKit/NSWindow dependency,
   safe to invoke on both the Emacs main thread for measurement and the OpenGL
   render thread for rasterization).  Supports font weight/italic/underline/
   strikethrough and full-color Emoji preservation.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#include "egfx_providers_internal.h"

/* Thread-safe LRU cache for resolved CoreText multi-font cascade instances. */
#define EGFX_CT_FONT_CACHE_CAP 32

typedef struct {
	bool used;
	char family[128];
	float size_px;
	uint32_t flags;
	uint64_t tick;
	CTFontRef font;
} egfx_ct_font_entry_t;

static pthread_mutex_t g_ct_font_mu = PTHREAD_MUTEX_INITIALIZER;
static egfx_ct_font_entry_t g_ct_font_cache[EGFX_CT_FONT_CACHE_CAP];
static uint64_t g_ct_font_clock = 0;

static void
egfx_ct_trim_segment (const char *start, const char *end,
                      char *out_name, size_t name_cap, float *out_scale)
{
	*out_scale = 1.0f;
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
	if (len >= name_cap)
		len = name_cap - 1;
	if (len > 0)
		memcpy(out_name, start, len);
	out_name[len] = '\0';
	if (at && at + 1 < end) {
		float sc = strtof(at + 1, NULL);
		if (sc >= 0.25f && sc <= 4.0f)
			*out_scale = sc;
	}
}

static CTFontDescriptorRef
egfx_ct_make_cascade_desc (const char *name, CGFloat pt, CTFontSymbolicTraits want)
{
	if (!name || !name[0])
		return NULL;
	CFStringRef fname = CFStringCreateWithCString(
		kCFAllocatorDefault, name, kCFStringEncodingUTF8);
	if (!fname)
		return NULL;
	CFNumberRef size_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberCGFloatType, &pt);
	CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(
		kCFAllocatorDefault, 4,
		&kCFTypeDictionaryKeyCallBacks,
		&kCFTypeDictionaryValueCallBacks);
	CFDictionarySetValue(attrs, kCTFontFamilyNameAttribute, fname);
	if (size_num) {
		CFDictionarySetValue(attrs, kCTFontSizeAttribute, size_num);
		CFRelease(size_num);
	}
	if (want != 0) {
		uint32_t raw_traits = (uint32_t) want;
		CFNumberRef tr_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &raw_traits);
		if (tr_num) {
			CFDictionaryRef tr_dict = CFDictionaryCreate(
				kCFAllocatorDefault,
				(const void *[]) { kCTFontSymbolicTrait },
				(const void *[]) { tr_num }, 1,
				&kCFTypeDictionaryKeyCallBacks,
				&kCFTypeDictionaryValueCallBacks);
			if (tr_dict) {
				CFDictionarySetValue(attrs, kCTFontTraitsAttribute, tr_dict);
				CFRelease(tr_dict);
			}
			CFRelease(tr_num);
		}
	}
	CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(attrs);
	CFRelease(attrs);
	CFRelease(fname);
	return desc;
}

static CTFontRef
egfx_ct_create_font (const char *family, float size_px, uint32_t flags)
{
	float sz = size_px > 4.0f ? size_px : 4.0f;
	uint32_t style_flags = flags & (EGFX_TEXT_BOLD | EGFX_TEXT_SEMIBOLD | EGFX_TEXT_ITALIC);
	const char *fam_key = (family && family[0]) ? family : "";

	pthread_mutex_lock(&g_ct_font_mu);
	g_ct_font_clock++;
	for (int i = 0; i < EGFX_CT_FONT_CACHE_CAP; i++) {
		egfx_ct_font_entry_t *e = &g_ct_font_cache[i];
		if (e->used && e->flags == style_flags &&
		    fabsf(e->size_px - sz) < 0.01f &&
		    strcmp(e->family, fam_key) == 0) {
			e->tick = g_ct_font_clock;
			CTFontRef hit = (CTFontRef) CFRetain(e->font);
			pthread_mutex_unlock(&g_ct_font_mu);
			return hit;
		}
	}
	pthread_mutex_unlock(&g_ct_font_mu);

	CGFloat pt = (CGFloat) sz;
	CTFontRef base = NULL;
	char primary[128] = {0};
	float primary_scale = 1.0f;
	const char *rest = NULL;

	if (fam_key[0]) {
		const char *comma = strchr(fam_key, ',');
		const char *seg_end = comma ? comma : (fam_key + strlen(fam_key));
		egfx_ct_trim_segment(fam_key, seg_end, primary, sizeof primary, &primary_scale);
		if (comma)
			rest = comma + 1;
	}

	if (primary[0]) {
		if (strcmp(primary, "mono") == 0 || strcmp(primary, "monospace") == 0) {
			base = CTFontCreateUIFontForLanguage(
				kCTFontUIFontUserFixedPitch, pt * primary_scale, NULL);
		} else if (strcmp(primary, "sans") != 0 && strcmp(primary, "system") != 0) {
			CFStringRef fname = CFStringCreateWithCString(
				kCFAllocatorDefault, primary, kCFStringEncodingUTF8);
			if (fname) {
				base = CTFontCreateWithName(fname, pt * primary_scale, NULL);
				CFRelease(fname);
			}
		}
	}
	if (!base)
		base = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, pt, NULL);
	if (!base)
		return NULL;

	CTFontSymbolicTraits want = 0;
	if (style_flags & (EGFX_TEXT_BOLD | EGFX_TEXT_SEMIBOLD))
		want |= kCTFontTraitBold;
	if (style_flags & EGFX_TEXT_ITALIC)
		want |= kCTFontTraitItalic;

	if (want != 0) {
		CTFontRef styled = CTFontCreateCopyWithSymbolicTraits(
			base, pt * primary_scale, NULL, want, want);
		if (styled) {
			CFRelease(base);
			base = styled;
		} else if ((want & kCTFontTraitBold) && (want & kCTFontTraitItalic)) {
			CTFontRef b = CTFontCreateCopyWithSymbolicTraits(
				base, pt * primary_scale, NULL, kCTFontTraitBold, kCTFontTraitBold);
			if (b) {
				CFRelease(base);
				base = b;
			}
			CTFontRef bi = CTFontCreateCopyWithSymbolicTraits(
				base, pt * primary_scale, NULL, kCTFontTraitItalic, kCTFontTraitItalic);
			if (bi) {
				CFRelease(base);
				base = bi;
			}
		}
	}

	/* Attach comma-separated fallback families (e.g. Emacs CJK font) via CoreText
	   cascade list so mixed Latin/CJK/Emoji strings shape in one CTLine pass. */
	if (rest && rest[0]) {
		CFMutableArrayRef cascades = CFArrayCreateMutable(
			kCFAllocatorDefault, 4, &kCFTypeArrayCallBacks);
		const char *p = rest;
		while (p && *p) {
			const char *c = strchr(p, ',');
			const char *end = c ? c : (p + strlen(p));
			char fb[128] = {0};
			float fb_scale = 1.0f;
			egfx_ct_trim_segment(p, end, fb, sizeof fb, &fb_scale);
			if (fb[0]) {
				CTFontDescriptorRef cd = egfx_ct_make_cascade_desc(
					fb, pt * fb_scale, want);
				if (cd) {
					CFArrayAppendValue(cascades, cd);
					CFRelease(cd);
				}
			}
			p = c ? (c + 1) : NULL;
		}
		if (CFArrayGetCount(cascades) > 0) {
			CFDictionaryRef attr = CFDictionaryCreate(
				kCFAllocatorDefault,
				(const void *[]) { kCTFontCascadeListAttribute },
				(const void *[]) { cascades }, 1,
				&kCFTypeDictionaryKeyCallBacks,
				&kCFTypeDictionaryValueCallBacks);
			if (attr) {
				CTFontDescriptorRef cdesc = CTFontDescriptorCreateWithAttributes(attr);
				if (cdesc) {
					CTFontRef with_fb = CTFontCreateCopyWithAttributes(
						base, pt * primary_scale, NULL, cdesc);
					if (with_fb) {
						CFRelease(base);
						base = with_fb;
					}
					CFRelease(cdesc);
				}
				CFRelease(attr);
			}
		}
		CFRelease(cascades);
	}

	pthread_mutex_lock(&g_ct_font_mu);
	int victim = 0;
	uint64_t oldest = UINT64_MAX;
	for (int i = 0; i < EGFX_CT_FONT_CACHE_CAP; i++) {
		if (!g_ct_font_cache[i].used) {
			victim = i;
			break;
		}
		if (g_ct_font_cache[i].tick < oldest) {
			oldest = g_ct_font_cache[i].tick;
			victim = i;
		}
	}
	egfx_ct_font_entry_t *slot = &g_ct_font_cache[victim];
	if (slot->used && slot->font)
		CFRelease(slot->font);
	slot->used = true;
	strncpy(slot->family, fam_key, sizeof(slot->family) - 1);
	slot->family[sizeof(slot->family) - 1] = '\0';
	slot->size_px = sz;
	slot->flags = style_flags;
	slot->tick = ++g_ct_font_clock;
	slot->font = (CTFontRef) CFRetain(base);
	pthread_mutex_unlock(&g_ct_font_mu);

	return base;
}

static CTLineRef
egfx_ct_create_line (const char *utf8, float size_px, const char *family, uint32_t flags)
{
	if (!utf8 || !utf8[0])
		return NULL;
	CFStringRef str = CFStringCreateWithCString(
		kCFAllocatorDefault, utf8, kCFStringEncodingUTF8);
	if (!str)
		return NULL;
	CTFontRef font = egfx_ct_create_font(family, size_px, flags);
	if (!font) {
		CFRelease(str);
		return NULL;
	}
	const void *keys[] = {
		kCTFontAttributeName,
		kCTForegroundColorFromContextAttributeName
	};
	const void *vals[] = {
		font,
		kCFBooleanTrue
	};
	CFDictionaryRef attrs = CFDictionaryCreate(
		kCFAllocatorDefault, keys, vals, 2,
		&kCFTypeDictionaryKeyCallBacks,
		&kCFTypeDictionaryValueCallBacks);
	CFAttributedStringRef astr = CFAttributedStringCreate(
		kCFAllocatorDefault, str, attrs);
	CTLineRef line = astr ? CTLineCreateWithAttributedString(astr) : NULL;
	if (astr) CFRelease(astr);
	if (attrs) CFRelease(attrs);
	CFRelease(font);
	CFRelease(str);
	return line;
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
	CTLineRef line = egfx_ct_create_line(utf8, size_px, family, flags);
	if (!line)
		return false;
	CGFloat ascent = 0.0, descent = 0.0, leading = 0.0;
	double typo_w = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
	CFRelease(line);
	if (out_w) *out_w = (float) (typo_w > 0.0 ? typo_w : 0.0);
	if (out_h) *out_h = (float) (ascent + descent + leading);
	if (out_ascent) *out_ascent = (float) ascent;
	if (out_descent) *out_descent = (float) descent;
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

	CTLineRef line = egfx_ct_create_line(utf8, size_px, family, flags);
	if (!line)
		return false;

	CGFloat ascent = 0.0, descent = 0.0, leading = 0.0;
	double typo_w = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
	CGRect opt = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseOpticalBounds);

	double pad = 2.0;
	double max_w = typo_w > (double) (opt.origin.x + opt.size.width)
		? typo_w : (double) (opt.origin.x + opt.size.width);
	int w = (int) ceil(max_w + pad * 2.0);
	int h = (int) ceil((double) (ascent + descent) + pad * 2.0);
	if (w < 1) w = 1;
	if (h < 1) h = 1;
	if (w > 2044) w = 2044;
	if (h > 512) h = 512;

	uint8_t *buf = calloc((size_t) w * (size_t) h * 4u, 1);
	if (!buf) {
		CFRelease(line);
		return false;
	}

	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef cg = CGBitmapContextCreate(
		buf, (size_t) w, (size_t) h, 8, (size_t) w * 4u, cs,
		kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
	CGColorSpaceRelease(cs);

	if (!cg) {
		free(buf);
		CFRelease(line);
		return false;
	}

	CGContextSetAllowsAntialiasing(cg, true);
	CGContextSetShouldAntialias(cg, true);
	CGContextSetShouldSmoothFonts(cg, false);
	CGContextSetAllowsFontSubpixelPositioning(cg, true);
	CGContextSetRGBFillColor(cg, 1.0, 1.0, 1.0, 1.0);
	CGContextSetRGBStrokeColor(cg, 1.0, 1.0, 1.0, 1.0);
	CGContextSetTextMatrix(cg, CGAffineTransformIdentity);
	CGFloat base_y = (CGFloat) (ceil(descent) + pad);
	CGContextSetTextPosition(cg, (CGFloat) pad, base_y);
	CTLineDraw(line, cg);

	CGFloat thick = (CGFloat) (size_px >= 24.0f ? 2.0f : 1.0f);
	if (flags & EGFX_TEXT_UNDERLINE) {
		CGFloat uy = base_y - (CGFloat) fmax(1.5, descent * 0.45);
		if (uy < 0.5) uy = 0.5;
		CGContextFillRect(cg, CGRectMake((CGFloat) pad, uy, (CGFloat) typo_w, thick));
	}
	if (flags & EGFX_TEXT_STRIKE) {
		CGFloat sy = base_y + (CGFloat) (ascent * 0.34);
		CGContextFillRect(cg, CGRectMake((CGFloat) pad, sy, (CGFloat) typo_w, thick));
	}

	CGContextRelease(cg);
	CFRelease(line);

	/* Auto-detect full-color emoji glyphs: monochrome glyphs drawn with white
	   fill satisfy R == G == B (premultiplied), whereas Apple Color Emoji
	   bitmaps write saturated RGB channels. */
	size_t n = (size_t) w * (size_t) h;
	bool is_color = false;
	for (size_t i = 0; i < n; i++) {
		uint8_t a = buf[i * 4u + 3u];
		if (a > 8u) {
			int r = buf[i * 4u + 0u];
			int g = buf[i * 4u + 1u];
			int b = buf[i * 4u + 2u];
			if (abs(r - g) > 3 || abs(g - b) > 3) {
				is_color = true;
				break;
			}
		}
	}

	if (is_color) {
		/* Un-premultiply RGB so GPU straight-alpha blending keeps vivid color. */
		for (size_t i = 0; i < n; i++) {
			uint8_t a = buf[i * 4u + 3u];
			if (a > 0 && a < 255) {
				uint32_t r = ((uint32_t) buf[i * 4u + 0u] * 255u) / a;
				uint32_t g = ((uint32_t) buf[i * 4u + 1u] * 255u) / a;
				uint32_t b = ((uint32_t) buf[i * 4u + 2u] * 255u) / a;
				buf[i * 4u + 0u] = (uint8_t) (r > 255u ? 255u : r);
				buf[i * 4u + 1u] = (uint8_t) (g > 255u ? 255u : g);
				buf[i * 4u + 2u] = (uint8_t) (b > 255u ? 255u : b);
			}
		}
	} else {
		/* Crisp white alpha mask so GPU shader tints any color with zero re-rasterize. */
		for (size_t i = 0; i < n; i++) {
			uint8_t a = buf[i * 4u + 3u];
			buf[i * 4u + 0u] = 255u;
			buf[i * 4u + 1u] = 255u;
			buf[i * 4u + 2u] = 255u;
			buf[i * 4u + 3u] = a;
		}
	}

	if (out_is_color) *out_is_color = is_color;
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

	CFURLRef url = CFURLCreateFromFileSystemRepresentation(
		kCFAllocatorDefault, (const UInt8 *) path, (CFIndex) strlen(path), false);
	if (!url)
		return false;
	CGImageSourceRef src = CGImageSourceCreateWithURL(url, NULL);
	CFRelease(url);
	if (!src)
		return false;

	/* Downsample oversized photos/album covers (e.g. 5400x5400 / 6000x6000)
	   via ImageIO thumbnailing and honor EXIF orientation automatically. */
	const int k_max_dim = 2048;
	CGImageRef img = NULL;
	CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
	int src_w = 0, src_h = 0, orient = 1;
	if (props) {
		CFNumberRef nw = CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
		CFNumberRef nh = CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
		CFNumberRef no = CFDictionaryGetValue(props, kCGImagePropertyOrientation);
		if (nw) CFNumberGetValue(nw, kCFNumberIntType, &src_w);
		if (nh) CFNumberGetValue(nh, kCFNumberIntType, &src_h);
		if (no) CFNumberGetValue(no, kCFNumberIntType, &orient);
		CFRelease(props);
	}
	if (src_w > k_max_dim || src_h > k_max_dim || orient > 1) {
		int max_px = (src_w > k_max_dim || src_h > k_max_dim)
			? k_max_dim : (src_w > src_h ? src_w : src_h);
		if (max_px < 1) max_px = k_max_dim;
		CFNumberRef max_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &max_px);
		if (max_num) {
			const void *tkeys[] = {
				kCGImageSourceCreateThumbnailFromImageAlways,
				kCGImageSourceThumbnailMaxPixelSize,
				kCGImageSourceCreateThumbnailWithTransform
			};
			const void *tvals[] = {
				kCFBooleanTrue,
				max_num,
				kCFBooleanTrue
			};
			CFDictionaryRef topts = CFDictionaryCreate(
				kCFAllocatorDefault, tkeys, tvals, 3,
				&kCFTypeDictionaryKeyCallBacks,
				&kCFTypeDictionaryValueCallBacks);
			if (topts) {
				img = CGImageSourceCreateThumbnailAtIndex(src, 0, topts);
				CFRelease(topts);
			}
			CFRelease(max_num);
		}
	}
	if (!img)
		img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
	CFRelease(src);
	if (!img)
		return false;

	size_t w = CGImageGetWidth(img);
	size_t h = CGImageGetHeight(img);
	if (w == 0 || h == 0 || w > 4096 || h > 4096) {
		CGImageRelease(img);
		return false;
	}

	uint8_t *buf = calloc(w * h * 4u, 1);
	if (!buf) {
		CGImageRelease(img);
		return false;
	}
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef cg = CGBitmapContextCreate(
		buf, w, h, 8, w * 4u, cs,
		kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
	CGColorSpaceRelease(cs);
	if (!cg) {
		free(buf);
		CGImageRelease(img);
		return false;
	}
	CGContextDrawImage(cg, CGRectMake(0, 0, (CGFloat) w, (CGFloat) h), img);
	CGContextRelease(cg);
	CGImageRelease(img);

	/* Un-premultiply RGB so GPU straight-alpha blending matches exact colors. */
	size_t n = w * h;
	for (size_t i = 0; i < n; i++) {
		uint8_t a = buf[i * 4u + 3u];
		if (a > 0 && a < 255) {
			uint32_t r = ((uint32_t) buf[i * 4u + 0u] * 255u) / a;
			uint32_t g = ((uint32_t) buf[i * 4u + 1u] * 255u) / a;
			uint32_t b = ((uint32_t) buf[i * 4u + 2u] * 255u) / a;
			buf[i * 4u + 0u] = (uint8_t) (r > 255u ? 255u : r);
			buf[i * 4u + 1u] = (uint8_t) (g > 255u ? 255u : g);
			buf[i * 4u + 2u] = (uint8_t) (b > 255u ? 255u : b);
		}
	}

	*out_rgba = buf;
	*out_w = (int) w;
	*out_h = (int) h;
	return true;
}
