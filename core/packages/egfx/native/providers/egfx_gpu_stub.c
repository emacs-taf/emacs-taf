/* egfx_gpu_stub.c --- Stub L1 GPU backend for unsupported OS targets  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

egfx_gpu_px_t *egfx_gpu_px_create (const egfx_gpu_desc_t *gpu) { (void) gpu; return NULL; }
void egfx_gpu_px_resize (egfx_gpu_px_t *g, int w, int h) { (void) g; (void) w; (void) h; }
void egfx_gpu_px_upload (egfx_gpu_px_t *g, const uint8_t *rgba, int w, int h)
{ (void) g; (void) rgba; (void) w; (void) h; }
bool egfx_gpu_px_render (egfx_gpu_px_t *g, int w, int h, const float clear_rgba[4])
{ (void) g; (void) w; (void) h; (void) clear_rgba; return false; }
bool egfx_gpu_px_grab (egfx_gpu_px_t *g, int w, int h,
                       const float clear_rgba[4], uint8_t *dst_rgba)
{ (void) g; (void) w; (void) h; (void) clear_rgba; (void) dst_rgba; return false; }
void egfx_gpu_px_destroy (egfx_gpu_px_t *g) { (void) g; }

egfx_gpu_2d_t *egfx_gpu_2d_create (const egfx_gpu_desc_t *gpu, const uint8_t font8x8[95][8])
{ (void) gpu; (void) font8x8; return NULL; }
void egfx_gpu_2d_resize (egfx_gpu_2d_t *g, int w, int h) { (void) g; (void) w; (void) h; }
void egfx_gpu_2d_upload_shapes (egfx_gpu_2d_t *g, const float *packed, int count)
{ (void) g; (void) packed; (void) count; }
void egfx_gpu_2d_patch_shape_row (egfx_gpu_2d_t *g, int idx, const float row36[36])
{ (void) g; (void) idx; (void) row36; }
void egfx_gpu_2d_upload_groups (egfx_gpu_2d_t *g, const float *buf8, int count)
{ (void) g; (void) buf8; (void) count; }
void egfx_gpu_2d_atlas_reset (egfx_gpu_2d_t *g) { (void) g; }
void egfx_gpu_2d_atlas_upload (egfx_gpu_2d_t *g, int x, int y, int w, int h, const uint8_t *rgba)
{ (void) g; (void) x; (void) y; (void) w; (void) h; (void) rgba; }
uint32_t egfx_gpu_2d_img_create (egfx_gpu_2d_t *g, int w, int h, const uint8_t *rgba)
{ (void) g; (void) w; (void) h; (void) rgba; return 0; }
void egfx_gpu_2d_img_destroy (egfx_gpu_2d_t *g, uint32_t handle) { (void) g; (void) handle; }
bool egfx_gpu_2d_begin_frame (egfx_gpu_2d_t *g, int w, int h,
                              const float clear_rgba[4], bool offscreen)
{ (void) g; (void) w; (void) h; (void) clear_rgba; (void) offscreen; return false; }
void egfx_gpu_2d_draw_shapes (egfx_gpu_2d_t *g, int w, int h, float scale, int base_idx, int count)
{ (void) g; (void) w; (void) h; (void) scale; (void) base_idx; (void) count; }
void egfx_gpu_2d_draw_image (egfx_gpu_2d_t *g, uint32_t img_handle, int w, int h, float scale,
                             const float rect[4], float radius, float opacity, const float clip[4])
{
	(void) g; (void) img_handle; (void) w; (void) h; (void) scale;
	(void) rect; (void) radius; (void) opacity; (void) clip;
}
void egfx_gpu_2d_draw_labels (egfx_gpu_2d_t *g, int w, int h, float scale,
                              const float *inst16, int count)
{ (void) g; (void) w; (void) h; (void) scale; (void) inst16; (void) count; }
bool egfx_gpu_2d_end_frame (egfx_gpu_2d_t *g, uint8_t *grab_dst_rgba, int grab_w, int grab_h)
{ (void) g; (void) grab_dst_rgba; (void) grab_w; (void) grab_h; return false; }
void egfx_gpu_2d_destroy (egfx_gpu_2d_t *g) { (void) g; }
