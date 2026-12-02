/* egfx_provider_pixels.c --- Built-in L1 "pixels" provider (pure ABI v3, zero GL)  -*- c-file-style: "linux" -*-
   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#endif

typedef struct {
	egfx_surface_t *surf;
	const egfx_host_api_t *host;
	egfx_gpu_px_t *gpu;
	egfx_pmutex_t mu;
	uint8_t *rgba;
	size_t rgba_cap;
	uint8_t *upload_buf;
	size_t upload_buf_cap;
	uint8_t *io_buf;
	size_t io_buf_cap;
	int w;
	int h;
	uint64_t gen;
	uint64_t uploaded_gen;
} px_state_t;

static void *
px_create (egfx_surface_t *surf, const egfx_host_api_t *host,
           const egfx_gpu_desc_t *gpu, const char *init_args)
{
	(void) init_args;
	if (!gpu)
		return NULL;
	px_state_t *st = calloc(1, sizeof *st);
	if (!st)
		return NULL;
	st->surf = surf;
	st->host = host;
	egfx_pmutex_init(&st->mu);

	st->gpu = egfx_gpu_px_create(gpu);
	if (!st->gpu) {
		egfx_pmutex_destroy(&st->mu);
		free(st);
		return NULL;
	}
	return st;
}

static void
px_resize (void *user, int phys_w, int phys_h, double scale)
{
	(void) scale;
	px_state_t *st = (px_state_t *) user;
	if (st && st->gpu)
		egfx_gpu_px_resize(st->gpu, phys_w, phys_h);
}

static bool
px_needs_redraw (void *user)
{
	px_state_t *st = (px_state_t *) user;
	if (!st)
		return false;
	egfx_pmutex_lock(&st->mu);
	bool dirty = (st->gen != st->uploaded_gen);
	egfx_pmutex_unlock(&st->mu);
	return dirty;
}

static void
px_sync_upload (px_state_t *st)
{
	bool need_upload = false;
	int pw = 0, ph = 0;
	uint64_t g = 0;
	egfx_pmutex_lock(&st->mu);
	if (st->rgba && st->w > 0 && st->h > 0 && st->gen != st->uploaded_gen) {
		/* Swap staging pointers under lock for zero-malloc/zero-memcpy upload. */
		uint8_t *tmp_ptr = st->upload_buf;
		size_t tmp_cap = st->upload_buf_cap;
		st->upload_buf = st->rgba;
		st->upload_buf_cap = st->rgba_cap;
		st->rgba = tmp_ptr;
		st->rgba_cap = tmp_cap;
		pw = st->w;
		ph = st->h;
		g = st->gen;
		need_upload = true;
	}
	egfx_pmutex_unlock(&st->mu);

	if (!need_upload || !st->upload_buf)
		return;
	egfx_gpu_px_upload(st->gpu, st->upload_buf, pw, ph);
	egfx_pmutex_lock(&st->mu);
	st->uploaded_gen = g;
	egfx_pmutex_unlock(&st->mu);
}

static bool
px_render (void *user, int phys_w, int phys_h, bool visible)
{
	px_state_t *st = (px_state_t *) user;
	if (!st || !st->gpu || !visible || phys_w <= 0 || phys_h <= 0)
		return false;
	px_sync_upload(st);

	egfx_surface_state_t ss;
	st->host->get_surface_state(st->surf, &ss);
	float clear_rgba[4] = {
		ss.bg_rgba[0], ss.bg_rgba[1], ss.bg_rgba[2],
		ss.transparent ? 0.0f : ss.bg_rgba[3]
	};
	return egfx_gpu_px_render(st->gpu, phys_w, phys_h, clear_rgba);
}

static bool
px_grab_rgba (void *user, int w, int h, uint8_t *dst_rgba)
{
	px_state_t *st = (px_state_t *) user;
	if (!st || !st->gpu || !dst_rgba || w <= 0 || h <= 0)
		return false;
	px_sync_upload(st);
	egfx_surface_state_t ss;
	st->host->get_surface_state(st->surf, &ss);
	float clear_rgba[4] = {
		ss.bg_rgba[0], ss.bg_rgba[1], ss.bg_rgba[2],
		ss.transparent ? 0.0f : ss.bg_rgba[3]
	};
	return egfx_gpu_px_grab(st->gpu, w, h, clear_rgba, dst_rgba);
}

static FILE *
px_fopen_read (const char *path)
{
#ifdef _WIN32
	int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
	if (wlen > 0) {
		wchar_t *wpath = (wchar_t *) malloc((size_t) wlen * sizeof(wchar_t));
		if (wpath) {
			MultiByteToWideChar(CP_UTF8, 0, path, -1, wpath, wlen);
			FILE *fp = _wfopen(wpath, L"rb");
			free(wpath);
			return fp;
		}
	}
#endif
	return fopen(path, "rb");
}

static bool
px_stage_bytes (px_state_t *st, const uint8_t *bytes, size_t blen,
                int w, int h, egfx_pixel_format_t fmt, int stride,
                char *err_buf, size_t err_cap)
{
	int bpp = (fmt == EGFX_PIXEL_RGB24) ? 3 : (fmt == EGFX_PIXEL_GRAY8) ? 1 : 4;
	int row_stride = stride > 0 ? stride : (w * bpp);
	if (!bytes || w <= 0 || h <= 0 || w > 8192 || h > 8192
	    || row_stride < w * bpp || blen < (size_t) row_stride * (size_t) h) {
		snprintf(err_buf, err_cap, "Invalid pixel buffer dimensions or byte length");
		return false;
	}
	size_t need = (size_t) w * (size_t) h * 4u;
	egfx_pmutex_lock(&st->mu);
	if (st->rgba_cap < need) {
		uint8_t *nb = realloc(st->rgba, need);
		if (!nb) {
			egfx_pmutex_unlock(&st->mu);
			snprintf(err_buf, err_cap, "Out of memory");
			return false;
		}
		st->rgba = nb;
		st->rgba_cap = need;
	}
	uint8_t *copy = st->rgba;
	if (fmt == EGFX_PIXEL_RGBA8 && row_stride == w * 4) {
		memcpy(copy, bytes, need);
	} else {
		for (int y = 0; y < h; y++) {
			const uint8_t *src = bytes + (size_t) y * (size_t) row_stride;
			uint8_t *dst = copy + (size_t) y * (size_t) w * 4u;
			if (fmt == EGFX_PIXEL_RGBA8) {
				memcpy(dst, src, (size_t) w * 4u);
			} else if (fmt == EGFX_PIXEL_BGRA8) {
				for (int x = 0; x < w; x++) {
					dst[x * 4 + 0] = src[x * 4 + 2];
					dst[x * 4 + 1] = src[x * 4 + 1];
					dst[x * 4 + 2] = src[x * 4 + 0];
					dst[x * 4 + 3] = src[x * 4 + 3];
				}
			} else if (fmt == EGFX_PIXEL_RGB24) {
				for (int x = 0; x < w; x++) {
					dst[x * 4 + 0] = src[x * 3 + 0];
					dst[x * 4 + 1] = src[x * 3 + 1];
					dst[x * 4 + 2] = src[x * 3 + 2];
					dst[x * 4 + 3] = 255;
				}
			} else {
				for (int x = 0; x < w; x++) {
					uint8_t g = src[x];
					dst[x * 4 + 0] = g;
					dst[x * 4 + 1] = g;
					dst[x * 4 + 2] = g;
					dst[x * 4 + 3] = 255;
				}
			}
		}
	}
	st->w = w;
	st->h = h;
	st->gen++;
	egfx_pmutex_unlock(&st->mu);
	if (st->host && st->host->request_redraw)
		st->host->request_redraw(st->surf);
	return true;
}

static bool
px_call (void *user, const char *method,
         const egfx_val_t *args, size_t nargs,
         egfx_val_t *out_result, char *err_buf, size_t err_cap)
{
	px_state_t *st = (px_state_t *) user;
	if (!st || !method)
		return false;
	if (strcmp(method, "present") == 0) {
		if (nargs < 4) {
			snprintf(err_buf, err_cap, "pixels present requires (bytes width height format [stride])");
			return false;
		}
		const uint8_t *bytes = NULL;
		size_t blen = 0;
		if (args[0].kind == EGFX_VAL_BYTES) {
			bytes = args[0].as.bytes.ptr; blen = args[0].as.bytes.len;
		} else if (args[0].kind == EGFX_VAL_STRING) {
			bytes = (const uint8_t *) args[0].as.str.ptr; blen = args[0].as.str.len;
		}
		int w = (int) (args[1].kind == EGFX_VAL_INT ? args[1].as.i : (int64_t) args[1].as.d);
		int h = (int) (args[2].kind == EGFX_VAL_INT ? args[2].as.i : (int64_t) args[2].as.d);
		egfx_pixel_format_t fmt = (egfx_pixel_format_t) (args[3].kind == EGFX_VAL_INT ? args[3].as.i : EGFX_PIXEL_RGBA8);
		int stride = (nargs >= 5 && args[4].kind == EGFX_VAL_INT) ? (int) args[4].as.i : 0;
		if (!px_stage_bytes(st, bytes, blen, w, h, fmt, stride, err_buf, err_cap))
			return false;
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}
	if (strcmp(method, "present-file") == 0) {
		if (nargs < 4 || args[0].kind != EGFX_VAL_STRING || !args[0].as.str.ptr) {
			snprintf(err_buf, err_cap, "pixels present-file requires (path width height format [stride])");
			return false;
		}
		const char *path = args[0].as.str.ptr;
		int w = (int) (args[1].kind == EGFX_VAL_INT ? args[1].as.i : (int64_t) args[1].as.d);
		int h = (int) (args[2].kind == EGFX_VAL_INT ? args[2].as.i : (int64_t) args[2].as.d);
		egfx_pixel_format_t fmt = (egfx_pixel_format_t) (args[3].kind == EGFX_VAL_INT ? args[3].as.i : EGFX_PIXEL_RGBA8);
		int stride = (nargs >= 5 && args[4].kind == EGFX_VAL_INT) ? (int) args[4].as.i : 0;
		int bpp = (fmt == EGFX_PIXEL_RGB24) ? 3 : (fmt == EGFX_PIXEL_GRAY8) ? 1 : 4;
		int row_stride = stride > 0 ? stride : (w * bpp);
		if (w <= 0 || h <= 0 || w > 8192 || h > 8192 || row_stride < w * bpp) {
			snprintf(err_buf, err_cap, "Invalid pixel buffer dimensions");
			return false;
		}
		size_t need = (size_t) row_stride * (size_t) h;
		if (st->io_buf_cap < need) {
			uint8_t *nb = realloc(st->io_buf, need);
			if (!nb) {
				snprintf(err_buf, err_cap, "Out of memory");
				return false;
			}
			st->io_buf = nb;
			st->io_buf_cap = need;
		}
		FILE *fp = px_fopen_read(path);
		if (!fp) {
			out_result->kind = EGFX_VAL_BOOL;
			out_result->as.b = false;
			return true;
		}
		size_t got = fread(st->io_buf, 1, need, fp);
		fclose(fp);
		if (got < need) {
			out_result->kind = EGFX_VAL_BOOL;
			out_result->as.b = false;
			return true;
		}
		if (fmt == EGFX_PIXEL_RGBA8 && row_stride == w * 4) {
			egfx_pmutex_lock(&st->mu);
			uint8_t *tmp_ptr = st->rgba;
			size_t tmp_cap = st->rgba_cap;
			st->rgba = st->io_buf;
			st->rgba_cap = st->io_buf_cap;
			st->io_buf = tmp_ptr;
			st->io_buf_cap = tmp_cap;
			st->w = w;
			st->h = h;
			st->gen++;
			egfx_pmutex_unlock(&st->mu);
			if (st->host && st->host->request_redraw)
				st->host->request_redraw(st->surf);
		} else if (!px_stage_bytes(st, st->io_buf, got, w, h, fmt, stride, err_buf, err_cap)) {
			return false;
		}
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}
	snprintf(err_buf, err_cap, "Unknown pixels method: %s", method);
	return false;
}

static void
px_destroy (void *user)
{
	px_state_t *st = (px_state_t *) user;
	if (!st)
		return;
	if (st->gpu) {
		egfx_gpu_px_destroy(st->gpu);
		st->gpu = NULL;
	}
	free(st->rgba);
	free(st->upload_buf);
	free(st->io_buf);
	egfx_pmutex_destroy(&st->mu);
	free(st);
}

const egfx_provider_vtable_t egfx_provider_pixels_vtable = {
	.abi_version  = EGFX_ABI_VERSION,
	.name         = "pixels",
	.create       = px_create,
	.resize       = px_resize,
	.render       = px_render,
	.needs_redraw = px_needs_redraw,
	.call         = px_call,
	.grab_rgba    = px_grab_rgba,
	.destroy      = px_destroy,
};
