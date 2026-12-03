/* egfx_text_win32.cpp --- Native DirectWrite + Direct2D + WIC provider  -*- c++ -*-

   Compiled with -fno-exceptions -fno-rtti and zero STL headers so the object
   carries zero libstdc++ dependency and links cleanly with MinGW gcc.
   Dynamically loads dwrite.dll and d2d1.dll at runtime so the module loads
   cleanly even on minimal Windows Server images.

   Supports:
   - Comma-separated Emacs font stacks ("Primary, Fallback@scale") with
     automatic CJK family range mapping and system font fallback
   - Exact DirectWrite baseline metrics (ascent / descent / width / height)
   - Crisp grayscale antialiasing + full-color Segoe UI Emoji preservation
   - WIC decoding for PNG/JPEG/GIF/TIFF/BMP/WebP with EGFX_IMAGE_MAX_DIM
     downsampling via IWICBitmapScaler

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef _WIN32_WINNT
#  define _WIN32_WINNT 0x0601
#endif
#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#  define NOMINMAX
#endif

#include <windows.h>
#include <objbase.h>
#include <d2d1.h>
#include <dwrite.h>
#include <wincodec.h>

#include <math.h>
#include <stdlib.h>
#include <string.h>

extern "C" {
#include "egfx_providers_internal.h"
}

/* Color font draw flag (Windows 8.1+); defined locally for older MinGW headers. */
#define EGFX_D2D1_DRAW_TEXT_ENABLE_COLOR_FONT ((D2D1_DRAW_TEXT_OPTIONS) 0x00000004u)

/* Explicit GUID definitions avoid external -luuid version variance across MinGW builds. */
static const GUID k_iid_dwrite_factory =
	{ 0xb859ee5a, 0xd838, 0x4b5b, { 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 } };
static const GUID k_iid_d2d1_factory =
	{ 0x06152247, 0x6f50, 0x465a, { 0x92, 0x45, 0x11, 0x8b, 0xfd, 0x3b, 0x60, 0x07 } };
static const GUID k_clsid_wic_factory =
	{ 0xcacaf262, 0x9370, 0x4615, { 0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a } };
static const GUID k_iid_wic_factory =
	{ 0xec5ec8a9, 0xc395, 0x4314, { 0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70 } };
static const GUID k_wic_fmt_pbgra32 =
	{ 0x6fddc324, 0x4e03, 0x4bfe, { 0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x10 } };
static const GUID k_wic_fmt_rgba32 =
	{ 0xf5c7ad2d, 0x6a8d, 0x43dd, { 0xa7, 0xa8, 0xa2, 0x99, 0x35, 0x26, 0x1a, 0xe9 } };

typedef HRESULT (WINAPI *pfn_dwrite_create_factory)(
	DWRITE_FACTORY_TYPE, REFIID, IUnknown **);
typedef HRESULT (WINAPI *pfn_d2d1_create_factory)(
	D2D1_FACTORY_TYPE, REFIID, const D2D1_FACTORY_OPTIONS *, void **);

struct w32_media_t {
	CRITICAL_SECTION mu;
	bool initialized;
	HMODULE mod_dwrite;
	HMODULE mod_d2d1;
	IDWriteFactory *dwrite;
	ID2D1Factory *d2d;
	IWICImagingFactory *wic;
};

static INIT_ONCE g_w32_once = INIT_ONCE_STATIC_INIT;
static w32_media_t g_w32;

static BOOL CALLBACK
w32_once_init (PINIT_ONCE once, PVOID param, PVOID *ctx)
{
	(void) once; (void) param; (void) ctx;
	InitializeCriticalSection(&g_w32.mu);
	return TRUE;
}

static void
w32_ensure_com_thread (void)
{
	HRESULT hr = CoInitializeEx(NULL, COINIT_MULTITHREADED);
	(void) hr; /* RPC_E_CHANGED_MODE is fine when Emacs already initialized STA. */
}

static void
w32_media_ensure_locked (void)
{
	if (g_w32.initialized)
		return;
	g_w32.initialized = true;
	w32_ensure_com_thread();

	if (!g_w32.wic) {
		CoCreateInstance(k_clsid_wic_factory, NULL, CLSCTX_INPROC_SERVER,
		                 k_iid_wic_factory, (void **) &g_w32.wic);
	}

	g_w32.mod_dwrite = LoadLibraryA("dwrite.dll");
	if (g_w32.mod_dwrite) {
		pfn_dwrite_create_factory fn = (pfn_dwrite_create_factory) (void *)
			GetProcAddress(g_w32.mod_dwrite, "DWriteCreateFactory");
		if (fn) {
			IUnknown *unk = NULL;
			if (SUCCEEDED(fn(DWRITE_FACTORY_TYPE_SHARED, k_iid_dwrite_factory, &unk)) && unk)
				g_w32.dwrite = (IDWriteFactory *) unk;
		}
	}

	g_w32.mod_d2d1 = LoadLibraryA("d2d1.dll");
	if (g_w32.mod_d2d1) {
		pfn_d2d1_create_factory fn = (pfn_d2d1_create_factory) (void *)
			GetProcAddress(g_w32.mod_d2d1, "D2D1CreateFactory");
		if (fn) {
			D2D1_FACTORY_OPTIONS opts;
			opts.debugLevel = D2D1_DEBUG_LEVEL_NONE;
			fn(D2D1_FACTORY_TYPE_MULTI_THREADED, k_iid_d2d1_factory,
			   &opts, (void **) &g_w32.d2d);
		}
	}
}

static int
w32_utf8_to_wide (const char *utf8, WCHAR *out, int out_cap)
{
	if (!utf8 || !utf8[0] || !out || out_cap <= 0)
		return 0;
	int n = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, out, out_cap);
	return n > 0 ? (n - 1) : 0;
}

static WCHAR *
w32_utf8_to_wide_alloc (const char *utf8, UINT32 *out_len)
{
	if (!utf8 || !utf8[0])
		return NULL;
	int needed = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
	if (needed <= 1)
		return NULL;
	WCHAR *buf = (WCHAR *) malloc((size_t) needed * sizeof(WCHAR));
	if (!buf)
		return NULL;
	int written = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, buf, needed);
	if (written <= 1) {
		free(buf);
		return NULL;
	}
	if (out_len)
		*out_len = (UINT32) (written - 1);
	return buf;
}

static bool
w32_family_exists (IDWriteFontCollection *coll, const WCHAR *wname)
{
	if (!coll || !wname || !wname[0])
		return false;
	UINT32 idx = 0;
	BOOL exists = FALSE;
	return SUCCEEDED(coll->FindFamilyName(wname, &idx, &exists)) && exists;
}

static void
w32_resolve_font_entry (const char *name, WCHAR *out, int cap)
{
	if (egfx_font_is_mono_alias(name)) {
		wcsncpy(out, L"Consolas", (size_t) cap - 1);
		out[cap - 1] = L'\0';
	} else if (egfx_font_is_sans_alias(name)) {
		wcsncpy(out, L"Segoe UI", (size_t) cap - 1);
		out[cap - 1] = L'\0';
	} else {
		w32_utf8_to_wide(name, out, cap);
	}
}

static IDWriteTextLayout *
w32_create_layout_locked (const char *utf8, float size_px,
                          const char *family, uint32_t flags)
{
	if (!g_w32.dwrite || !utf8 || !utf8[0])
		return NULL;

	float sz = size_px > 4.0f ? size_px : 4.0f;
	egfx_font_entry_t stack[EGFX_FONT_STACK_MAX];
	int nstack = egfx_font_stack_parse(family, stack, EGFX_FONT_STACK_MAX);

	IDWriteFontCollection *sys_coll = NULL;
	g_w32.dwrite->GetSystemFontCollection(&sys_coll, FALSE);

	WCHAR primary[128] = L"Segoe UI";
	float primary_scale = 1.0f;
	int primary_idx = -1;
	for (int i = 0; i < nstack; i++) {
		WCHAR cand[128] = { 0 };
		w32_resolve_font_entry(stack[i].name, cand, 128);
		if (cand[0] && (!sys_coll || w32_family_exists(sys_coll, cand))) {
			wcsncpy(primary, cand, 127);
			primary[127] = L'\0';
			primary_scale = stack[i].scale;
			primary_idx = i;
			break;
		}
	}

	/* Locate first available secondary font (e.g. Emacs CJK fallback family). */
	WCHAR secondary[128] = { 0 };
	float secondary_scale = 1.0f;
	for (int i = (primary_idx >= 0 ? primary_idx + 1 : 1); i < nstack; i++) {
		WCHAR cand[128] = { 0 };
		w32_resolve_font_entry(stack[i].name, cand, 128);
		if (cand[0] && (!sys_coll || w32_family_exists(sys_coll, cand))) {
			wcsncpy(secondary, cand, 127);
			secondary[127] = L'\0';
			secondary_scale = stack[i].scale;
			break;
		}
	}
	if (sys_coll)
		sys_coll->Release();

	DWRITE_FONT_WEIGHT weight = DWRITE_FONT_WEIGHT_NORMAL;
	if (flags & EGFX_TEXT_BOLD)
		weight = DWRITE_FONT_WEIGHT_BOLD;
	else if (flags & EGFX_TEXT_SEMIBOLD)
		weight = DWRITE_FONT_WEIGHT_SEMI_BOLD;
	DWRITE_FONT_STYLE style = (flags & EGFX_TEXT_ITALIC)
		? DWRITE_FONT_STYLE_ITALIC : DWRITE_FONT_STYLE_NORMAL;

	IDWriteTextFormat *fmt = NULL;
	HRESULT hr = g_w32.dwrite->CreateTextFormat(
		primary, NULL, weight, style, DWRITE_FONT_STRETCH_NORMAL,
		sz * primary_scale, L"", &fmt);
	if (FAILED(hr) || !fmt)
		return NULL;
	fmt->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);

	UINT32 wlen = 0;
	WCHAR *wstr = w32_utf8_to_wide_alloc(utf8, &wlen);
	if (!wstr) {
		fmt->Release();
		return NULL;
	}

	IDWriteTextLayout *layout = NULL;
	hr = g_w32.dwrite->CreateTextLayout(wstr, wlen, fmt, 100000.0f, 10000.0f, &layout);
	fmt->Release();

	if (SUCCEEDED(hr) && layout && secondary[0]) {
		/* Apply Emacs's CJK fallback family + rescale factor to CJK/fullwidth runs. */
		UINT32 i = 0;
		while (i < wlen) {
			if (wstr[i] >= 0x2E80u) {
				UINT32 start = i;
				while (i < wlen && wstr[i] >= 0x2E80u)
					i++;
				DWRITE_TEXT_RANGE range = { start, i - start };
				layout->SetFontFamilyName(secondary, range);
				if (fabsf(secondary_scale - primary_scale) > 0.01f)
					layout->SetFontSize(sz * secondary_scale, range);
			} else {
				i++;
			}
		}
	}

	free(wstr);
	return SUCCEEDED(hr) ? layout : NULL;
}

extern "C" bool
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

	InitOnceExecuteOnce(&g_w32_once, w32_once_init, NULL, NULL);
	EnterCriticalSection(&g_w32.mu);
	w32_media_ensure_locked();

	IDWriteTextLayout *layout = w32_create_layout_locked(utf8, size_px, family, flags);
	if (!layout) {
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	DWRITE_TEXT_METRICS tm;
	memset(&tm, 0, sizeof tm);
	HRESULT hr = layout->GetMetrics(&tm);
	DWRITE_LINE_METRICS lm;
	memset(&lm, 0, sizeof lm);
	UINT32 lc = 0;
	layout->GetLineMetrics(&lm, 1, &lc);
	layout->Release();
	LeaveCriticalSection(&g_w32.mu);

	if (FAILED(hr))
		return false;

	float w = tm.widthIncludingTrailingWhitespace > 0.0f
		? tm.widthIncludingTrailingWhitespace : tm.width;
	float h = tm.height > 0.0f ? tm.height : size_px;
	float asc = (lc > 0 && lm.baseline > 0.0f) ? lm.baseline : (h * 0.80f);
	float dsc = h > asc ? (h - asc) : 0.0f;

	if (out_w) *out_w = w;
	if (out_h) *out_h = h;
	if (out_ascent) *out_ascent = asc;
	if (out_descent) *out_descent = dsc;
	return true;
}

extern "C" bool
egfx_text_rasterize_ex (const char *utf8, float size_px, const char *family,
                        uint32_t flags, uint8_t **out_rgba,
                        int *out_w, int *out_h, bool *out_is_color)
{
	if (!utf8 || !utf8[0] || !out_rgba || !out_w || !out_h)
		return false;
	if (out_is_color) *out_is_color = false;

	InitOnceExecuteOnce(&g_w32_once, w32_once_init, NULL, NULL);
	EnterCriticalSection(&g_w32.mu);
	w32_media_ensure_locked();
	if (!g_w32.dwrite || !g_w32.d2d || !g_w32.wic) {
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	IDWriteTextLayout *layout = w32_create_layout_locked(utf8, size_px, family, flags);
	if (!layout) {
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	DWRITE_TEXT_METRICS tm;
	memset(&tm, 0, sizeof tm);
	HRESULT hr = layout->GetMetrics(&tm);
	DWRITE_LINE_METRICS lm;
	memset(&lm, 0, sizeof lm);
	UINT32 lc = 0;
	layout->GetLineMetrics(&lm, 1, &lc);
	if (FAILED(hr)) {
		layout->Release();
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	float typo_w = tm.widthIncludingTrailingWhitespace > tm.width
		? tm.widthIncludingTrailingWhitespace : tm.width;
	float typo_h = tm.height > 0.0f ? tm.height : size_px;
	float asc = (lc > 0 && lm.baseline > 0.0f) ? lm.baseline : (typo_h * 0.80f);
	float dsc = typo_h > asc ? (typo_h - asc) : 0.0f;

	const float pad = 2.0f;
	int w = (int) ceilf(typo_w + pad * 2.0f);
	int h = (int) ceilf(typo_h + pad * 2.0f);
	if (w < 1) w = 1;
	if (h < 1) h = 1;
	if (w > 2044) w = 2044;
	if (h > 512) h = 512;

	IWICBitmap *bmp = NULL;
	hr = g_w32.wic->CreateBitmap((UINT) w, (UINT) h, k_wic_fmt_pbgra32,
	                             WICBitmapCacheOnLoad, &bmp);
	if (FAILED(hr) || !bmp) {
		layout->Release();
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	D2D1_RENDER_TARGET_PROPERTIES rt_props;
	memset(&rt_props, 0, sizeof rt_props);
	rt_props.type = D2D1_RENDER_TARGET_TYPE_SOFTWARE;
	rt_props.pixelFormat.format = DXGI_FORMAT_B8G8R8A8_UNORM;
	rt_props.pixelFormat.alphaMode = D2D1_ALPHA_MODE_PREMULTIPLIED;
	rt_props.dpiX = 96.0f;
	rt_props.dpiY = 96.0f;

	ID2D1RenderTarget *rt = NULL;
	hr = g_w32.d2d->CreateWicBitmapRenderTarget(bmp, &rt_props, &rt);
	if (FAILED(hr) || !rt) {
		bmp->Release();
		layout->Release();
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	ID2D1SolidColorBrush *brush = NULL;
	D2D1_COLOR_F white = { 1.0f, 1.0f, 1.0f, 1.0f };
	hr = rt->CreateSolidColorBrush(&white, NULL, &brush);
	if (FAILED(hr) || !brush) {
		rt->Release();
		bmp->Release();
		layout->Release();
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	rt->BeginDraw();
	D2D1_COLOR_F transparent = { 0.0f, 0.0f, 0.0f, 0.0f };
	rt->Clear(&transparent);
	rt->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
	D2D1_POINT_2F origin = { pad, pad };
	rt->DrawTextLayout(origin, layout, brush, EGFX_D2D1_DRAW_TEXT_ENABLE_COLOR_FONT);

	float thick = size_px >= 24.0f ? 2.0f : 1.0f;
	if (flags & EGFX_TEXT_UNDERLINE) {
		float uy = pad + asc + fmaxf(1.5f, dsc * 0.45f);
		if (uy + thick > (float) h) uy = fmaxf(0.0f, (float) h - thick);
		D2D1_RECT_F ur = { pad, uy, pad + typo_w, uy + thick };
		rt->FillRectangle(&ur, brush);
	}
	if (flags & EGFX_TEXT_STRIKE) {
		float sy = pad + asc - asc * 0.34f;
		D2D1_RECT_F sr = { pad, sy, pad + typo_w, sy + thick };
		rt->FillRectangle(&sr, brush);
	}
	hr = rt->EndDraw(NULL, NULL);

	brush->Release();
	rt->Release();
	layout->Release();

	uint8_t *buf = NULL;
	if (SUCCEEDED(hr)) {
		WICRect rect = { 0, 0, w, h };
		IWICBitmapLock *lock = NULL;
		if (SUCCEEDED(bmp->Lock(&rect, WICBitmapLockRead, &lock)) && lock) {
			UINT cb = 0, stride = 0;
			BYTE *ptr = NULL;
			if (SUCCEEDED(lock->GetStride(&stride)) &&
			    SUCCEEDED(lock->GetDataPointer(&cb, &ptr)) && ptr) {
				buf = (uint8_t *) malloc((size_t) w * (size_t) h * 4u);
				if (buf) {
					for (int row = 0; row < h; row++)
						memcpy(buf + (size_t) row * (size_t) w * 4u,
						       ptr + (size_t) row * (size_t) stride,
						       (size_t) w * 4u);
				}
			}
			lock->Release();
		}
	}
	bmp->Release();
	LeaveCriticalSection(&g_w32.mu);

	if (!buf)
		return false;

	egfx_text_finalize_pixels(buf, w, h, true, true, out_is_color);
	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	return true;
}

extern "C" bool
egfx_image_load_file (const char *path,
                      uint8_t **out_rgba, int *out_w, int *out_h)
{
	if (!path || !path[0] || !out_rgba || !out_w || !out_h)
		return false;

	WCHAR *wpath = w32_utf8_to_wide_alloc(path, NULL);
	if (!wpath)
		return false;

	InitOnceExecuteOnce(&g_w32_once, w32_once_init, NULL, NULL);
	EnterCriticalSection(&g_w32.mu);
	w32_media_ensure_locked();
	if (!g_w32.wic) {
		LeaveCriticalSection(&g_w32.mu);
		free(wpath);
		return false;
	}

	IWICBitmapDecoder *decoder = NULL;
	HRESULT hr = g_w32.wic->CreateDecoderFromFilename(
		wpath, NULL, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &decoder);
	free(wpath);
	if (FAILED(hr) || !decoder) {
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	IWICBitmapFrameDecode *frame = NULL;
	hr = decoder->GetFrame(0, &frame);
	decoder->Release();
	if (FAILED(hr) || !frame) {
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	UINT src_w = 0, src_h = 0;
	hr = frame->GetSize(&src_w, &src_h);
	if (FAILED(hr) || src_w == 0 || src_h == 0) {
		frame->Release();
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	int w = (int) src_w, h = (int) src_h;
	IWICBitmapSource *source = frame;
	IWICBitmapScaler *scaler = NULL;
	if (w > EGFX_IMAGE_MAX_DIM || h > EGFX_IMAGE_MAX_DIM) {
		egfx_image_fit_bounds(w, h, EGFX_IMAGE_MAX_DIM, &w, &h);
		if (SUCCEEDED(g_w32.wic->CreateBitmapScaler(&scaler)) && scaler) {
			if (SUCCEEDED(scaler->Initialize(frame, (UINT) w, (UINT) h,
			                                 WICBitmapInterpolationModeFant))) {
				source = scaler;
			} else {
				scaler->Release();
				scaler = NULL;
			}
		}
	}

	if (w <= 0 || h <= 0 || w > EGFX_IMAGE_HARD_LIMIT || h > EGFX_IMAGE_HARD_LIMIT) {
		if (scaler) scaler->Release();
		frame->Release();
		LeaveCriticalSection(&g_w32.mu);
		return false;
	}

	IWICFormatConverter *conv = NULL;
	hr = g_w32.wic->CreateFormatConverter(&conv);
	uint8_t *buf = NULL;
	if (SUCCEEDED(hr) && conv) {
		hr = conv->Initialize(source, k_wic_fmt_rgba32, WICBitmapDitherTypeNone,
		                      NULL, 0.0, WICBitmapPaletteTypeCustom);
		if (SUCCEEDED(hr)) {
			UINT stride = (UINT) w * 4u;
			UINT total = stride * (UINT) h;
			buf = (uint8_t *) malloc(total);
			if (buf) {
				if (FAILED(conv->CopyPixels(NULL, stride, total, buf))) {
					free(buf);
					buf = NULL;
				}
			}
		}
		conv->Release();
	}

	if (scaler) scaler->Release();
	frame->Release();
	LeaveCriticalSection(&g_w32.mu);

	if (!buf)
		return false;

	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	return true;
}
