/* egfx_providers_init.c --- Registers built-in L1 providers via public ABI v3.
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

static void *
blitter_create (const egfx_gpu_desc_t *gpu)
{
	return egfx_gpu_px_create(gpu);
}

static void
blitter_resize (void *b, int phys_w, int phys_h)
{
	egfx_gpu_px_resize((egfx_gpu_px_t *) b, phys_w, phys_h);
}

static void
blitter_upload (void *b, const uint8_t *rgba, int w, int h)
{
	egfx_gpu_px_upload((egfx_gpu_px_t *) b, rgba, w, h);
}

static bool
blitter_render (void *b, int phys_w, int phys_h, const float clear_rgba[4])
{
	return egfx_gpu_px_render((egfx_gpu_px_t *) b, phys_w, phys_h, clear_rgba);
}

static bool
blitter_grab (void *b, int w, int h, const float clear_rgba[4], uint8_t *dst_rgba)
{
	return egfx_gpu_px_grab((egfx_gpu_px_t *) b, w, h, clear_rgba, dst_rgba);
}

static void
blitter_destroy (void *b)
{
	egfx_gpu_px_destroy((egfx_gpu_px_t *) b);
}

void
egfx_register_builtin_providers (const egfx_host_api_t *host)
{
	static const egfx_prov_blitter_ops_t ops = {
		.create  = blitter_create,
		.resize  = blitter_resize,
		.upload  = blitter_upload,
		.render  = blitter_render,
		.grab    = blitter_grab,
		.destroy = blitter_destroy,
	};
	egfx_core_set_text_measurer(egfx_text_measure);
	egfx_core_set_pixel_blitter(&ops);
	if (!host || !host->register_provider)
		return;
	host->register_provider(&egfx_provider_pixels_vtable);
	host->register_provider(&egfx_provider_2d_vtable);
}
