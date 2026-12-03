/* egfx_text_stub.c --- Non-macOS fallback text/image stubs  -*- c-file-style: "linux" -*-
   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

bool
egfx_text_measure (const char *utf8, float size_px, const char *family,
                   uint32_t flags, float *out_w, float *out_h,
                   float *out_ascent, float *out_descent)
{
	(void) utf8; (void) size_px; (void) family; (void) flags;
	(void) out_w; (void) out_h; (void) out_ascent; (void) out_descent;
	return false;
}

bool
egfx_text_rasterize_ex (const char *utf8, float size_px, const char *family,
                        uint32_t flags, uint8_t **out_rgba,
                        int *out_w, int *out_h, bool *out_is_color)
{
	(void) utf8; (void) size_px; (void) family; (void) flags;
	(void) out_rgba; (void) out_w; (void) out_h; (void) out_is_color;
	return false;
}

bool
egfx_image_load_file (const char *path,
                      uint8_t **out_rgba, int *out_w, int *out_h)
{
	(void) path; (void) out_rgba; (void) out_w; (void) out_h;
	return false;
}
