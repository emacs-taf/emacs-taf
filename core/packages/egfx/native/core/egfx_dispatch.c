/* egfx_dispatch.c --- Zero-GL L0 surface dispatch, staged blitting & TIFF encode  -*- c-file-style: "linux" -*-

   Dispatches rendering, resize, and offscreen snapshots to the surface's
   `egfx_provider_vtable_t', presents external `host->upload_pixels' frames
   through the platform's native Metal / D3D11 / Vulkan pixel blitter, and
   encodes zero-disk uncompressed RGB24 TIFF snapshots for Emacs.

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#include "egfx_internal.h"

#include <stdlib.h>
#include <string.h>

static egfx_blitter_ops_t g_blitter;

void
egfx_core_set_pixel_blitter (const egfx_blitter_ops_t *ops)
{
	if (ops)
		g_blitter = *ops;
	else
		memset(&g_blitter, 0, sizeof g_blitter);
}

void
egfx_core_destroy_blitter (egfx_surface_t *s)
{
	if (!s || !s->blit_px)
		return;
	if (g_blitter.destroy)
		g_blitter.destroy(s->blit_px);
	s->blit_px = NULL;
	s->blit_uploaded_gen = 0;
}

bool
egfx_core_needs_redraw (egfx_surface_t *s)
{
	if (!s || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return false;
	if (s->vtable && s->vtable->needs_redraw && s->provider_user)
		return s->vtable->needs_redraw(s->provider_user);
	return true;
}

void
egfx_core_resize_surface (egfx_surface_t *s, int phys_w, int phys_h, double scale)
{
	if (!s || phys_w <= 0 || phys_h <= 0)
		return;
	if (s->vtable && s->vtable->resize && s->provider_user)
		s->vtable->resize(s->provider_user, phys_w, phys_h, scale);
	if (s->blit_px && g_blitter.resize)
		g_blitter.resize(s->blit_px, phys_w, phys_h);
}

static bool
egfx_sync_staged_to_blitter (egfx_surface_t *s, float clear_rgba[4])
{
	if (!g_blitter.create || !g_blitter.upload || !g_blitter.render)
		return false;

	bool has_staged = false;
	bool need_upload = false;
	int pw = 0, ph = 0;
	uint64_t gen = 0;

	egfx_mutex_lock(&s->mu);
	clear_rgba[0] = s->cfg.bg_rgba[0];
	clear_rgba[1] = s->cfg.bg_rgba[1];
	clear_rgba[2] = s->cfg.bg_rgba[2];
	clear_rgba[3] = s->cfg.transparent ? 0.0f : s->cfg.bg_rgba[3];
	if (s->staged_rgba && s->staged_w > 0 && s->staged_h > 0) {
		has_staged = true;
		if (s->staged_gen != s->blit_uploaded_gen) {
			/* Pointer swap avoids full-frame malloc/memcpy on 60 FPS video. */
			uint8_t *tmp = s->staged_upload;
			size_t tmp_cap = s->staged_upload_cap;
			s->staged_upload = s->staged_rgba;
			s->staged_upload_cap = s->staged_cap;
			s->staged_rgba = tmp;
			s->staged_cap = tmp_cap;
			pw = s->staged_w;
			ph = s->staged_h;
			gen = s->staged_gen;
			need_upload = true;
		}
	}
	egfx_mutex_unlock(&s->mu);

	if (!has_staged && !s->blit_px)
		return false;
	if (!s->blit_px) {
		s->blit_px = g_blitter.create(&s->gpu_desc);
		if (!s->blit_px)
			return false;
		if (s->phys_w > 0 && s->phys_h > 0 && g_blitter.resize)
			g_blitter.resize(s->blit_px, s->phys_w, s->phys_h);
	}
	if (need_upload && s->staged_upload) {
		g_blitter.upload(s->blit_px, s->staged_upload, pw, ph);
		s->blit_uploaded_gen = gen;
	}
	return true;
}

bool
egfx_core_render_surface (egfx_surface_t *s, int phys_w, int phys_h)
{
	if (!s || phys_w <= 0 || phys_h <= 0)
		return false;
	if (s->vtable && s->vtable->render && s->provider_user) {
		atomic_store_explicit(&s->in_render, 1, memory_order_release);
		bool direct = s->vtable->render(s->provider_user, phys_w, phys_h, true);
		atomic_store_explicit(&s->in_render, 0, memory_order_release);
		if (direct)
			return true;
	}
	float clear_rgba[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
	if (!egfx_sync_staged_to_blitter(s, clear_rgba))
		return false;
	return g_blitter.render(s->blit_px, phys_w, phys_h, clear_rgba);
}

bool
egfx_core_grab_rgba (egfx_surface_t *s, int w, int h, uint8_t *dst_rgba)
{
	if (!s || !dst_rgba || w <= 0 || h <= 0)
		return false;
	if (s->vtable && s->vtable->grab_rgba && s->provider_user) {
		if (s->vtable->grab_rgba(s->provider_user, w, h, dst_rgba))
			return true;
	}
	if (!g_blitter.grab)
		return false;
	float clear_rgba[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
	if (!egfx_sync_staged_to_blitter(s, clear_rgba))
		return false;
	return g_blitter.grab(s->blit_px, w, h, clear_rgba, dst_rgba);
}

/* Zero-disk uncompressed RGB24 TIFF encoder (exact format Emacs displays natively). */
static void
put_u16_le (uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t) (v & 0xFF);
	p[1] = (uint8_t) ((v >> 8) & 0xFF);
}

static void
put_u32_le (uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t) (v & 0xFF);
	p[1] = (uint8_t) ((v >> 8) & 0xFF);
	p[2] = (uint8_t) ((v >> 16) & 0xFF);
	p[3] = (uint8_t) ((v >> 24) & 0xFF);
}

static void
put_ifd (uint8_t *p, uint16_t tag, uint16_t type, uint32_t count, uint32_t val)
{
	put_u16_le(p + 0, tag);
	put_u16_le(p + 2, type);
	put_u32_le(p + 4, count);
	put_u32_le(p + 8, val);
}

uint8_t *
egfx_encode_tiff_rgb24 (const uint8_t *rgba, int w, int h, size_t *out_len)
{
	if (!rgba || w <= 0 || h <= 0 || !out_len)
		return NULL;
	const uint32_t pixel_bytes = (uint32_t) w * (uint32_t) h * 3u;
	const uint32_t ifd_entries = 11u;
	const uint32_t bps_off = 8u + 2u + ifd_entries * 12u + 4u;
	const uint32_t data_off = bps_off + 6u;
	const size_t total = (size_t) data_off + (size_t) pixel_bytes;

	uint8_t *buf = malloc(total);
	if (!buf)
		return NULL;
	buf[0] = 'I'; buf[1] = 'I';
	put_u16_le(buf + 2, 42);
	put_u32_le(buf + 4, 8);
	put_u16_le(buf + 8, (uint16_t) ifd_entries);

	uint8_t *e = buf + 10;
	put_ifd(e, 256, 4, 1, (uint32_t) w);            e += 12;
	put_ifd(e, 257, 4, 1, (uint32_t) h);            e += 12;
	put_ifd(e, 258, 3, 3, bps_off);                 e += 12;
	put_ifd(e, 259, 3, 1, 1);                       e += 12;
	put_ifd(e, 262, 3, 1, 2);                       e += 12;
	put_ifd(e, 273, 4, 1, data_off);                e += 12;
	put_ifd(e, 277, 3, 1, 3);                       e += 12;
	put_ifd(e, 278, 4, 1, (uint32_t) h);            e += 12;
	put_ifd(e, 279, 4, 1, pixel_bytes);             e += 12;
	put_ifd(e, 284, 3, 1, 1);                       e += 12;
	put_ifd(e, 296, 3, 1, 1);                       e += 12;
	put_u32_le(e, 0);

	put_u16_le(buf + bps_off + 0, 8);
	put_u16_le(buf + bps_off + 2, 8);
	put_u16_le(buf + bps_off + 4, 8);

	uint8_t *dst = buf + data_off;
	const size_t npx = (size_t) w * (size_t) h;
	for (size_t i = 0; i < npx; i++) {
		dst[i * 3 + 0] = rgba[i * 4 + 0];
		dst[i * 3 + 1] = rgba[i * 4 + 1];
		dst[i * 3 + 2] = rgba[i * 4 + 2];
	}
	*out_len = total;
	return buf;
}
