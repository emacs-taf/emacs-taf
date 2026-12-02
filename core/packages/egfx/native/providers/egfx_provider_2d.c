/* egfx_provider_2d.c --- Built-in L1 "egfx-2d" GPU engine (pure ABI v3, zero GL)  -*- c-file-style: "linux" -*-

   Dual-mode GPU 2D engine:
   1. Immediate draw-list mode (`submit`, `set-shapes`, `add-label`, `add-image`,
      `commit`) for stateless 60 FPS visualizers, charts, and games.
   2. Retained native scene mode (`scene-apply`, `scene-stats`) with O(1)
      ID-addressed hash table, hierarchical Transform/Clip/Opacity Layer Groups,
      single-call compact binary delta protocol, strict z-layer batched
      rendering, analytical SDF drop shadows, 2048x2048 shelf-packed HiDPI
      native text atlas, and GPU-textured rounded image quads.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define D2_ATLAS_SIZE           2048
#define D2_ATLAS_HASH_CAP       4096
#define D2_MAX_LABELS           4096
#define D2_IMG_CACHE_CAP        96
#define D2_MAX_IMAGES           512

/* Binary delta opcodes for `scene-apply'. */
#define D2_OP_CLEAR                 1u
#define D2_OP_SET_BG                2u
#define D2_OP_UPSERT_GROUP          3u
#define D2_OP_REMOVE_GROUP          4u
#define D2_OP_UPSERT_SHAPE          5u
#define D2_OP_UPSERT_TEXT           6u
#define D2_OP_UPSERT_IMAGE          7u
#define D2_OP_REMOVE_ITEM           8u
#define D2_OP_UPSERT_BOX_COMPACT    9u
#define D2_OP_UPSERT_SHADOW_COMPACT 10u
#define D2_OP_UPSERT_TEXT_COMPACT   11u

#define D2_BOX_FLAG_FILL            1u
#define D2_BOX_FLAG_STROKE          2u
#define D2_BOX_FLAG_CLIP            4u
#define D2_BOX_FLAG_RADIUS          32u
#define D2_BOX_FLAG_LW              64u
#define D2_TEXT_FLAG_HAS_CLIP       0x01000000u

/* Immediate-mode `submit-frame' meta opcodes. */
#define D2_IM_OP_LABEL              1u
#define D2_IM_OP_IMAGE_FILE         2u

#define D2_MAX_PATCHES              64

typedef struct {
	float x, y, size;
	int align;
	uint32_t flags;
	float rgba[4];
	float clip[4];
	int group_slot;
	char *text;
	char family[128];
} d2_label_t;

typedef struct {
	bool used;
	uint64_t hash;
	int size_half_px;
	uint32_t flags;
	char family[128];
	char *text;
	int phys_w;
	int phys_h;
	float u0, v0, du, dv;
	bool is_color;
} d2_atlas_entry_t;

typedef struct {
	float x, y, w, h;
	float radius;
	float opacity;
	float clip[4];
	int group_slot;
	bool is_rgba;
	char *path;
	uint8_t *rgba;
	int src_w;
	int src_h;
	uint64_t hash;
} d2_image_t;

typedef struct {
	bool used;
	bool is_rgba;
	uint64_t hash;
	char *path;
	int src_w;
	int src_h;
	uint32_t tex;
	uint64_t lru_tick;
} d2_img_cache_t;

/* Retained native scene types */
typedef struct {
	bool used;
	bool tombstone;
	uint32_t id;
	uint32_t parent_id;
	int32_t z_index;
	float tx, ty;
	float scale;
	float opacity;
	float clip[4];
	bool visible;
	uint32_t gl_slot;
} d2_group_t;

typedef struct {
	float tx, ty;
	float scale;
	float opacity;
	bool has_clip;
	float clip[4];
	int32_t z_off;
	bool visible;
} d2_world_xform_t;

typedef enum {
	D2_SITEM_SHAPE = 1,
	D2_SITEM_TEXT  = 2,
	D2_SITEM_IMAGE = 3
} d2_sitem_kind_t;

typedef struct {
	bool used;
	bool tombstone;
	uint32_t id;
	uint32_t group_id;
	int32_t z;
	uint32_t order;
	int32_t gl_idx;
	d2_sitem_kind_t kind;
	float shape[32];
	d2_label_t text;
	d2_image_t image;
} d2_scene_item_t;

typedef struct {
	int32_t eff_z;
	uint32_t order;
	uint32_t id;
	d2_sitem_kind_t kind;
	int payload_idx;   /* index into temporary packed shape/image/label array */
	uint32_t item_slot; /* index in st->items at snapshot time */
	int32_t final_gl_idx;
} d2_draw_ref_t;

typedef struct {
	d2_sitem_kind_t kind;
	int32_t gl_idx;
	uint32_t id;
} d2_patch_t;

typedef struct {
	int32_t z;
	int shape_start;
	int shape_count;
	int image_start;
	int image_count;
	int label_start;
	int label_count;
} d2_z_batch_t;

typedef struct {
	egfx_surface_t *surf;
	const egfx_host_api_t *host;
	egfx_gpu_2d_t *gpu;
	egfx_pmutex_t mu;

	float *label_inst_buf;
	int label_inst_cap;

	/* 2048x2048 Shelf-Packed Text Atlas */
	int atlas_cx;
	int atlas_cy;
	int atlas_shelf_h;
	int atlas_count;
	uint64_t atlas_epoch;
	d2_atlas_entry_t atlas[D2_ATLAS_HASH_CAP];

	/* Mode flag: false = immediate draw list, true = retained native scene */
	bool scene_mode;

	/* Immediate mode staged/active buffers */
	float *staged_floats;
	int staged_cmd_count;
	d2_label_t *staged_labels;
	int staged_label_count;
	int staged_label_cap;
	d2_image_t *staged_images;
	int staged_image_count;
	int staged_image_cap;

	float *active_floats;
	int active_cmd_count;
	d2_label_t *active_labels;
	int active_label_count;
	d2_image_t *active_images;
	int active_image_count;
	uint64_t active_gen;

	/* Retained scene hash tables (protected by st->mu) */
	d2_group_t *groups;
	uint32_t group_cap;
	uint32_t group_count;
	uint32_t group_tombstones;

	d2_scene_item_t *items;
	uint32_t item_cap;
	uint32_t item_count;
	uint32_t item_tombstones;

	bool scene_has_bg;
	float scene_bg[4];
	uint64_t scene_gen;
	uint64_t structure_gen;
	uint64_t xform_gen;
	uint64_t patch_gen;
	d2_patch_t patches[D2_MAX_PATCHES];
	int patch_count;

	/* GL-side cached draw buffers */
	uint64_t uploaded_gen;
	uint64_t uploaded_structure_gen;
	uint64_t uploaded_xform_gen;
	uint64_t uploaded_patch_gen;
	bool uploaded_scene_mode;
	int draw_instance_count;
	bool draw_has_clear;
	float draw_clear_rgba[4];

	d2_world_xform_t *gl_groups;
	uint32_t *gl_group_ids;
	int gl_group_count; /* includes slot 0 identity */

	d2_image_t *gl_images;
	int gl_image_count;
	d2_label_t *gl_labels;
	int gl_label_count;
	d2_z_batch_t *gl_batches;
	int gl_batch_count;

	d2_image_t *gl_imm_images;
	int gl_imm_image_count;
	d2_label_t *gl_imm_labels;
	int gl_imm_label_count;

	d2_img_cache_t img_cache[D2_IMG_CACHE_CAP];
	uint64_t img_cache_clock;
} d2_state_t;

/* Compact public-domain 8x8 printable ASCII bitmap font (codes 32..126). */
static const uint8_t k_font8x8[95][8] = {
	{0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00}, {0x18,0x3C,0x3C,0x18,0x18,0x00,0x18,0x00},
	{0x66,0x66,0x24,0x00,0x00,0x00,0x00,0x00}, {0x36,0x36,0x7F,0x36,0x7F,0x36,0x36,0x00},
	{0x18,0x3E,0x60,0x3C,0x06,0x7C,0x18,0x00}, {0x62,0x64,0x08,0x10,0x26,0x46,0x00,0x00},
	{0x38,0x44,0x38,0x76,0xDC,0xCC,0x76,0x00}, {0x18,0x18,0x30,0x00,0x00,0x00,0x00,0x00},
	{0x0C,0x18,0x30,0x30,0x30,0x18,0x0C,0x00}, {0x30,0x18,0x0C,0x0C,0x0C,0x18,0x30,0x00},
	{0x00,0x66,0x3C,0xFF,0x3C,0x66,0x00,0x00}, {0x00,0x18,0x18,0x7E,0x18,0x18,0x00,0x00},
	{0x00,0x00,0x00,0x00,0x00,0x18,0x18,0x30}, {0x00,0x00,0x00,0x7E,0x00,0x00,0x00,0x00},
	{0x00,0x00,0x00,0x00,0x00,0x18,0x18,0x00}, {0x02,0x06,0x0C,0x18,0x30,0x60,0x40,0x00},
	{0x3C,0x66,0x6E,0x76,0x66,0x66,0x3C,0x00}, {0x18,0x38,0x18,0x18,0x18,0x18,0x7E,0x00},
	{0x3C,0x66,0x06,0x1C,0x30,0x60,0x7E,0x00}, {0x3C,0x66,0x06,0x1C,0x06,0x66,0x3C,0x00},
	{0x0C,0x1C,0x3C,0x6C,0x7E,0x0C,0x0C,0x00}, {0x7E,0x60,0x7C,0x06,0x06,0x66,0x3C,0x00},
	{0x3C,0x60,0x7C,0x66,0x66,0x66,0x3C,0x00}, {0x7E,0x06,0x0C,0x18,0x30,0x30,0x30,0x00},
	{0x3C,0x66,0x66,0x3C,0x66,0x66,0x3C,0x00}, {0x3C,0x66,0x66,0x3E,0x06,0x0C,0x38,0x00},
	{0x00,0x18,0x18,0x00,0x18,0x18,0x00,0x00}, {0x00,0x18,0x18,0x00,0x18,0x18,0x30,0x00},
	{0x0C,0x18,0x30,0x60,0x30,0x18,0x0C,0x00}, {0x00,0x00,0x7E,0x00,0x7E,0x00,0x00,0x00},
	{0x30,0x18,0x0C,0x06,0x0C,0x18,0x30,0x00}, {0x3C,0x66,0x06,0x1C,0x18,0x00,0x18,0x00},
	{0x3C,0x66,0x6E,0x6A,0x6E,0x60,0x3C,0x00}, {0x18,0x3C,0x66,0x66,0x7E,0x66,0x66,0x00},
	{0x7C,0x66,0x66,0x7C,0x66,0x66,0x7C,0x00}, {0x3C,0x66,0x60,0x60,0x60,0x66,0x3C,0x00},
	{0x78,0x6C,0x66,0x66,0x66,0x6C,0x78,0x00}, {0x7E,0x60,0x60,0x78,0x60,0x60,0x7E,0x00},
	{0x7E,0x60,0x60,0x78,0x60,0x60,0x60,0x00}, {0x3C,0x66,0x60,0x6E,0x66,0x66,0x3E,0x00},
	{0x66,0x66,0x66,0x7E,0x66,0x66,0x66,0x00}, {0x3C,0x18,0x18,0x18,0x18,0x18,0x3C,0x00},
	{0x1E,0x0C,0x0C,0x0C,0x6C,0x6C,0x38,0x00}, {0x66,0x6C,0x78,0x70,0x78,0x6C,0x66,0x00},
	{0x60,0x60,0x60,0x60,0x60,0x60,0x7E,0x00}, {0x63,0x77,0x7F,0x6B,0x63,0x63,0x63,0x00},
	{0x66,0x76,0x7E,0x7E,0x6E,0x66,0x66,0x00}, {0x3C,0x66,0x66,0x66,0x66,0x66,0x3C,0x00},
	{0x7C,0x66,0x66,0x7C,0x60,0x60,0x60,0x00}, {0x3C,0x66,0x66,0x66,0x6A,0x6C,0x36,0x00},
	{0x7C,0x66,0x66,0x7C,0x6C,0x66,0x66,0x00}, {0x3C,0x66,0x60,0x3C,0x06,0x66,0x3C,0x00},
	{0x7E,0x18,0x18,0x18,0x18,0x18,0x18,0x00}, {0x66,0x66,0x66,0x66,0x66,0x66,0x3C,0x00},
	{0x66,0x66,0x66,0x66,0x66,0x3C,0x18,0x00}, {0x63,0x63,0x63,0x6B,0x7F,0x77,0x63,0x00},
	{0x66,0x66,0x3C,0x18,0x3C,0x66,0x66,0x00}, {0x66,0x66,0x66,0x3C,0x18,0x18,0x18,0x00},
	{0x7E,0x06,0x0C,0x18,0x30,0x60,0x7E,0x00}, {0x3C,0x30,0x30,0x30,0x30,0x30,0x3C,0x00},
	{0x40,0x60,0x30,0x18,0x0C,0x06,0x02,0x00}, {0x3C,0x0C,0x0C,0x0C,0x0C,0x0C,0x3C,0x00},
	{0x18,0x3C,0x66,0x00,0x00,0x00,0x00,0x00}, {0x00,0x00,0x00,0x00,0x00,0x00,0x7E,0x00},
	{0x30,0x18,0x0C,0x00,0x00,0x00,0x00,0x00}, {0x00,0x00,0x3C,0x06,0x3E,0x66,0x3E,0x00},
	{0x60,0x60,0x7C,0x66,0x66,0x66,0x7C,0x00}, {0x00,0x00,0x3C,0x60,0x60,0x60,0x3C,0x00},
	{0x06,0x06,0x3E,0x66,0x66,0x66,0x3E,0x00}, {0x00,0x00,0x3C,0x66,0x7E,0x60,0x3C,0x00},
	{0x1C,0x30,0x7C,0x30,0x30,0x30,0x30,0x00}, {0x00,0x00,0x3E,0x66,0x66,0x3E,0x06,0x3C},
	{0x60,0x60,0x7C,0x66,0x66,0x66,0x66,0x00}, {0x18,0x00,0x38,0x18,0x18,0x18,0x3C,0x00},
	{0x0C,0x00,0x1C,0x0C,0x0C,0x0C,0x6C,0x38}, {0x60,0x60,0x66,0x6C,0x78,0x6C,0x66,0x00},
	{0x38,0x18,0x18,0x18,0x18,0x18,0x3C,0x00}, {0x00,0x00,0x66,0x7F,0x7F,0x6B,0x63,0x00},
	{0x00,0x00,0x7C,0x66,0x66,0x66,0x66,0x00}, {0x00,0x00,0x3C,0x66,0x66,0x66,0x3C,0x00},
	{0x00,0x00,0x7C,0x66,0x66,0x7C,0x60,0x60}, {0x00,0x00,0x3E,0x66,0x66,0x3E,0x06,0x06},
	{0x00,0x00,0x7C,0x66,0x60,0x60,0x60,0x00}, {0x00,0x00,0x3E,0x60,0x3C,0x06,0x7C,0x00},
	{0x30,0x30,0x7C,0x30,0x30,0x30,0x1C,0x00}, {0x00,0x00,0x66,0x66,0x66,0x66,0x3E,0x00},
	{0x00,0x00,0x66,0x66,0x66,0x3C,0x18,0x00}, {0x00,0x00,0x63,0x6B,0x7F,0x3E,0x36,0x00},
	{0x00,0x00,0x66,0x3C,0x18,0x3C,0x66,0x00}, {0x00,0x00,0x66,0x66,0x66,0x3E,0x06,0x3C},
	{0x00,0x00,0x7E,0x0C,0x18,0x30,0x7E,0x00}, {0x0E,0x18,0x18,0x70,0x18,0x18,0x0E,0x00},
	{0x18,0x18,0x18,0x18,0x18,0x18,0x18,0x00}, {0x70,0x18,0x18,0x0E,0x18,0x18,0x70,0x00},
	{0x32,0x4C,0x00,0x00,0x00,0x00,0x00,0x00},
};

static uint64_t
d2_hash_bytes (const uint8_t *data, size_t len, uint64_t seed)
{
	uint64_t h = seed ? seed : 14695981039346656037ULL;
	for (size_t i = 0; i < len; i++) {
		h ^= data[i];
		h *= 1099511628211ULL;
	}
	return h;
}

static uint64_t
d2_hash_label (const char *text, const char *family, int size_half_px, uint32_t flags)
{
	uint64_t h = 14695981039346656037ULL;
	for (const unsigned char *p = (const unsigned char *) text; *p; p++) {
		h ^= *p; h *= 1099511628211ULL;
	}
	h ^= 0xFFu; h *= 1099511628211ULL;
	for (const unsigned char *p = (const unsigned char *) family; *p; p++) {
		h ^= *p; h *= 1099511628211ULL;
	}
	h ^= (uint64_t) size_half_px; h *= 1099511628211ULL;
	h ^= (uint64_t) flags * 2654435761ULL;
	return h;
}

static uint32_t
d2_hash_u32 (uint32_t x)
{
	x ^= x >> 16;
	x *= 0x7feb352du;
	x ^= x >> 15;
	x *= 0x846ca68bu;
	x ^= x >> 16;
	return x;
}

static void
d2_free_labels (d2_label_t *arr, int count)
{
	if (!arr) return;
	for (int i = 0; i < count; i++)
		free(arr[i].text);
	free(arr);
}

static d2_label_t *
d2_clone_labels (const d2_label_t *src, int count)
{
	if (!src || count <= 0) return NULL;
	d2_label_t *dst = calloc((size_t) count, sizeof *dst);
	if (!dst) return NULL;
	for (int i = 0; i < count; i++) {
		dst[i] = src[i];
		dst[i].text = NULL;
		if (src[i].text) {
			size_t n = strlen(src[i].text);
			dst[i].text = malloc(n + 1);
			if (dst[i].text) memcpy(dst[i].text, src[i].text, n + 1);
		}
	}
	return dst;
}

static void
d2_free_images (d2_image_t *arr, int count)
{
	if (!arr) return;
	for (int i = 0; i < count; i++) {
		free(arr[i].path);
		free(arr[i].rgba);
	}
	free(arr);
}

static d2_image_t *
d2_clone_images (const d2_image_t *src, int count)
{
	if (!src || count <= 0) return NULL;
	d2_image_t *dst = calloc((size_t) count, sizeof *dst);
	if (!dst) return NULL;
	for (int i = 0; i < count; i++) {
		dst[i] = src[i];
		dst[i].path = NULL;
		dst[i].rgba = NULL;
		if (!src[i].is_rgba && src[i].path) {
			size_t n = strlen(src[i].path);
			dst[i].path = malloc(n + 1);
			if (dst[i].path) memcpy(dst[i].path, src[i].path, n + 1);
		} else if (src[i].is_rgba && src[i].rgba && src[i].src_w > 0 && src[i].src_h > 0) {
			size_t sz = (size_t) src[i].src_w * (size_t) src[i].src_h * 4u;
			dst[i].rgba = malloc(sz);
			if (dst[i].rgba) memcpy(dst[i].rgba, src[i].rgba, sz);
		}
	}
	return dst;
}

/* Fallback 8x8 ASCII software rasterizer when native CoreText is absent. */
static bool
d2_rasterize_ascii_fallback (const char *utf8, float phys_size,
                             uint8_t **out_rgba, int *out_w, int *out_h)
{
	if (!utf8 || !utf8[0]) return false;
	int scale = (int) lroundf(phys_size / 8.0f);
	if (scale < 1) scale = 1;
	if (scale > 16) scale = 16;
	int len = (int) strlen(utf8);
	int w = len * 8 * scale;
	int h = 8 * scale;
	if (w > 2044) w = 2044;
	if (h > 512) h = 512;
	uint8_t *buf = calloc((size_t) w * (size_t) h * 4u, 1);
	if (!buf) return false;
	for (int i = 0; i < len; i++) {
		unsigned char c = (unsigned char) utf8[i];
		int idx = (c >= 32 && c <= 126) ? (c - 32) : ('?' - 32);
		for (int gy = 0; gy < 8; gy++) {
			uint8_t bits = k_font8x8[idx][gy];
			for (int gx = 0; gx < 8; gx++) {
				if (!(bits & (0x80u >> gx))) continue;
				for (int sy = 0; sy < scale; sy++) {
					int py = gy * scale + sy;
					for (int sx = 0; sx < scale; sx++) {
						int px = (i * 8 + gx) * scale + sx;
						if (px >= w || py >= h) continue;
						uint8_t *p = buf + ((size_t) py * (size_t) w + (size_t) px) * 4u;
						p[0] = 255; p[1] = 255; p[2] = 255; p[3] = 255;
					}
				}
			}
		}
	}
	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	return true;
}

/* -------------------------------------------------------------------------
   2048x2048 Shelf-Packed Text Atlas
   ------------------------------------------------------------------------- */

static void
d2_atlas_reset (d2_state_t *st)
{
	for (int i = 0; i < D2_ATLAS_HASH_CAP; i++) {
		if (st->atlas[i].used) {
			free(st->atlas[i].text);
			st->atlas[i].text = NULL;
			st->atlas[i].used = false;
		}
	}
	st->atlas_cx = 1;
	st->atlas_cy = 1;
	st->atlas_shelf_h = 0;
	st->atlas_count = 0;
	st->atlas_epoch++;
	if (st->gpu)
		egfx_gpu_2d_atlas_reset(st->gpu);
}

static d2_atlas_entry_t *
d2_atlas_get (d2_state_t *st, const char *text, const char *family,
              float phys_size, uint32_t flags)
{
	if (!text || !text[0] || !st->gpu) return NULL;
	if (st->atlas_cx == 0) {
		st->atlas_cx = 1;
		st->atlas_cy = 1;
	}
	const char *fam = family ? family : "";
	int size_q = (int) lroundf(phys_size * 2.0f);
	if (size_q < 8) size_q = 8;
	uint64_t h = d2_hash_label(text, fam, size_q, flags);
	uint32_t mask = D2_ATLAS_HASH_CAP - 1;
	uint32_t idx = (uint32_t) (h & mask);

	for (uint32_t probe = 0; probe < D2_ATLAS_HASH_CAP; probe++) {
		d2_atlas_entry_t *e = &st->atlas[(idx + probe) & mask];
		if (!e->used)
			break;
		if (e->hash == h && e->size_half_px == size_q && e->flags == flags
		    && strcmp(e->family, fam) == 0 && e->text && strcmp(e->text, text) == 0)
			return e;
	}

	uint8_t *rgba = NULL;
	int rw = 0, rh = 0;
	bool is_color = false;
	float rsize = (float) size_q * 0.5f;
	if (!egfx_text_rasterize_ex(text, rsize, fam[0] ? fam : NULL, flags,
	                            &rgba, &rw, &rh, &is_color)) {
		if (!d2_rasterize_ascii_fallback(text, rsize, &rgba, &rw, &rh))
			return NULL;
	}
	if (rw <= 0 || rh <= 0 || rw > D2_ATLAS_SIZE - 2 || rh > D2_ATLAS_SIZE - 2) {
		free(rgba);
		return NULL;
	}

	/* Reset atlas if load > 70% or shelf overflows. */
	if (st->atlas_count >= (D2_ATLAS_HASH_CAP * 7) / 10)
		d2_atlas_reset(st);
	if (st->atlas_cx + rw + 2 >= D2_ATLAS_SIZE) {
		st->atlas_cx = 1;
		st->atlas_cy += st->atlas_shelf_h + 2;
		st->atlas_shelf_h = 0;
	}
	if (st->atlas_cy + rh + 2 >= D2_ATLAS_SIZE) {
		d2_atlas_reset(st);
	}

	int ax = st->atlas_cx;
	int ay = st->atlas_cy;
	st->atlas_cx += rw + 2;
	if (rh > st->atlas_shelf_h)
		st->atlas_shelf_h = rh;

	egfx_gpu_2d_atlas_upload(st->gpu, ax, ay, rw, rh, rgba);
	free(rgba);

	d2_atlas_entry_t *slot = NULL;
	for (uint32_t probe = 0; probe < D2_ATLAS_HASH_CAP; probe++) {
		d2_atlas_entry_t *e = &st->atlas[(idx + probe) & mask];
		if (!e->used) {
			slot = e;
			break;
		}
	}
	if (!slot)
		return NULL;

	size_t tlen = strlen(text);
	slot->text = malloc(tlen + 1);
	if (!slot->text)
		return NULL;
	memcpy(slot->text, text, tlen + 1);
	snprintf(slot->family, sizeof slot->family, "%s", fam);
	slot->hash = h;
	slot->size_half_px = size_q;
	slot->flags = flags;
	slot->phys_w = rw;
	slot->phys_h = rh;
	slot->u0 = (float) ax / (float) D2_ATLAS_SIZE;
	slot->v0 = (float) ay / (float) D2_ATLAS_SIZE;
	slot->du = (float) rw / (float) D2_ATLAS_SIZE;
	slot->dv = (float) rh / (float) D2_ATLAS_SIZE;
	slot->is_color = is_color;
	slot->used = true;
	st->atlas_count++;
	return slot;
}

static d2_img_cache_t *
d2_get_image_tex (d2_state_t *st, const d2_image_t *img)
{
	if (!img || !st->gpu) return NULL;
	if (!img->is_rgba && (!img->path || !img->path[0])) return NULL;
	if (img->is_rgba && (!img->rgba || img->src_w <= 0 || img->src_h <= 0)) return NULL;

	st->img_cache_clock++;
	int victim = -1;
	uint64_t oldest = UINT64_MAX;
	for (int i = 0; i < D2_IMG_CACHE_CAP; i++) {
		d2_img_cache_t *e = &st->img_cache[i];
		if (e->used) {
			bool hit = false;
			if (e->is_rgba == img->is_rgba && e->hash == img->hash) {
				if (img->is_rgba)
					hit = (e->src_w == img->src_w && e->src_h == img->src_h);
				else
					hit = (e->path && strcmp(e->path, img->path) == 0);
			}
			if (hit) {
				e->lru_tick = st->img_cache_clock;
				return e;
			}
			if (e->lru_tick < oldest) {
				oldest = e->lru_tick;
				victim = i;
			}
		} else if (victim < 0 || st->img_cache[victim].used) {
			victim = i;
			oldest = 0;
		}
	}

	uint8_t *decoded = NULL;
	const uint8_t *pixels = NULL;
	int iw = 0, ih = 0;
	if (img->is_rgba) {
		pixels = img->rgba;
		iw = img->src_w;
		ih = img->src_h;
	} else {
		if (!egfx_image_load_file(img->path, &decoded, &iw, &ih))
			return NULL;
		pixels = decoded;
	}

	d2_img_cache_t *slot = &st->img_cache[victim];
	if (slot->used) {
		if (slot->tex)
			egfx_gpu_2d_img_destroy(st->gpu, slot->tex);
		free(slot->path);
		memset(slot, 0, sizeof *slot);
	}
	slot->tex = egfx_gpu_2d_img_create(st->gpu, iw, ih, pixels);
	free(decoded);
	if (!slot->tex)
		return NULL;

	slot->is_rgba = img->is_rgba;
	slot->hash = img->hash;
	slot->src_w = iw;
	slot->src_h = ih;
	if (!img->is_rgba && img->path) {
		size_t plen = strlen(img->path);
		slot->path = malloc(plen + 1);
		if (slot->path) memcpy(slot->path, img->path, plen + 1);
	}
	slot->lru_tick = st->img_cache_clock;
	slot->used = true;
	return slot;
}

/* -------------------------------------------------------------------------
   Retained Native Scene Hash Tables (Groups + Items)
   ------------------------------------------------------------------------- */

static void
d2_scene_item_free_payload (d2_scene_item_t *it)
{
	if (!it) return;
	if (it->kind == D2_SITEM_TEXT) {
		free(it->text.text);
		it->text.text = NULL;
	} else if (it->kind == D2_SITEM_IMAGE) {
		free(it->image.path);
		free(it->image.rgba);
		it->image.path = NULL;
		it->image.rgba = NULL;
	}
}

static void
d2_scene_clear_locked (d2_state_t *st)
{
	if (st->items) {
		for (uint32_t i = 0; i < st->item_cap; i++) {
			if (st->items[i].used)
				d2_scene_item_free_payload(&st->items[i]);
		}
		memset(st->items, 0, (size_t) st->item_cap * sizeof(d2_scene_item_t));
	}
	st->item_count = 0;
	st->item_tombstones = 0;

	if (st->groups)
		memset(st->groups, 0, (size_t) st->group_cap * sizeof(d2_group_t));
	st->group_count = 0;
	st->group_tombstones = 0;
	st->scene_has_bg = false;
}

static bool
d2_groups_grow (d2_state_t *st, uint32_t new_cap)
{
	d2_group_t *ng = calloc(new_cap, sizeof *ng);
	if (!ng) return false;
	uint32_t mask = new_cap - 1;
	if (st->groups) {
		for (uint32_t i = 0; i < st->group_cap; i++) {
			if (st->groups[i].used && !st->groups[i].tombstone) {
				uint32_t idx = d2_hash_u32(st->groups[i].id) & mask;
				while (ng[idx].used)
					idx = (idx + 1) & mask;
				ng[idx] = st->groups[i];
			}
		}
		free(st->groups);
	}
	st->groups = ng;
	st->group_cap = new_cap;
	st->group_tombstones = 0;
	return true;
}

static d2_group_t *
d2_group_find (const d2_state_t *st, uint32_t gid)
{
	if (!st->groups || st->group_cap == 0 || gid == 0)
		return NULL;
	uint32_t mask = st->group_cap - 1;
	uint32_t idx = d2_hash_u32(gid) & mask;
	for (uint32_t p = 0; p < st->group_cap; p++) {
		d2_group_t *g = &st->groups[(idx + p) & mask];
		if (!g->used && !g->tombstone)
			return NULL;
		if (g->used && !g->tombstone && g->id == gid)
			return g;
	}
	return NULL;
}

static d2_group_t *
d2_group_upsert (d2_state_t *st, uint32_t gid)
{
	if (gid == 0) return NULL;
	if (st->group_cap == 0) {
		if (!d2_groups_grow(st, 64)) return NULL;
	} else if ((st->group_count + st->group_tombstones + 1) * 10 >= st->group_cap * 6) {
		uint32_t ncap = (st->group_count * 2 >= st->group_cap)
			? st->group_cap * 2 : st->group_cap;
		if (!d2_groups_grow(st, ncap)) return NULL;
	}
	uint32_t mask = st->group_cap - 1;
	uint32_t idx = d2_hash_u32(gid) & mask;
	d2_group_t *tomb = NULL;
	for (uint32_t p = 0; p < st->group_cap; p++) {
		d2_group_t *g = &st->groups[(idx + p) & mask];
		if (g->used && !g->tombstone && g->id == gid)
			return g;
		if (g->tombstone && !tomb)
			tomb = g;
		if (!g->used && !g->tombstone) {
			d2_group_t *dst = tomb ? tomb : g;
			if (dst->tombstone) st->group_tombstones--;
			memset(dst, 0, sizeof *dst);
			dst->used = true;
			dst->id = gid;
			dst->scale = 1.0f;
			dst->opacity = 1.0f;
			dst->visible = true;
			st->group_count++;
			return dst;
		}
	}
	return NULL;
}

static void
d2_group_remove (d2_state_t *st, uint32_t gid)
{
	d2_group_t *g = d2_group_find(st, gid);
	if (!g) return;
	g->used = false;
	g->tombstone = true;
	st->group_count--;
	st->group_tombstones++;
}

static bool
d2_items_grow (d2_state_t *st, uint32_t new_cap)
{
	d2_scene_item_t *ni = calloc(new_cap, sizeof *ni);
	if (!ni) return false;
	uint32_t mask = new_cap - 1;
	if (st->items) {
		for (uint32_t i = 0; i < st->item_cap; i++) {
			if (st->items[i].used && !st->items[i].tombstone) {
				uint32_t idx = d2_hash_u32(st->items[i].id) & mask;
				while (ni[idx].used)
					idx = (idx + 1) & mask;
				ni[idx] = st->items[i];
			}
		}
		free(st->items);
	}
	st->items = ni;
	st->item_cap = new_cap;
	st->item_tombstones = 0;
	return true;
}

static d2_scene_item_t *
d2_item_find (const d2_state_t *st, uint32_t id)
{
	if (!st->items || st->item_cap == 0)
		return NULL;
	uint32_t mask = st->item_cap - 1;
	uint32_t idx = d2_hash_u32(id) & mask;
	for (uint32_t p = 0; p < st->item_cap; p++) {
		d2_scene_item_t *it = &st->items[(idx + p) & mask];
		if (!it->used && !it->tombstone)
			return NULL;
		if (it->used && !it->tombstone && it->id == id)
			return it;
	}
	return NULL;
}

static d2_scene_item_t *
d2_item_upsert (d2_state_t *st, uint32_t id)
{
	if (st->item_cap == 0) {
		if (!d2_items_grow(st, 512)) return NULL;
	} else if ((st->item_count + st->item_tombstones + 1) * 10 >= st->item_cap * 6) {
		uint32_t ncap = (st->item_count * 2 >= st->item_cap)
			? st->item_cap * 2 : st->item_cap;
		if (!d2_items_grow(st, ncap)) return NULL;
	}
	uint32_t mask = st->item_cap - 1;
	uint32_t idx = d2_hash_u32(id) & mask;
	d2_scene_item_t *tomb = NULL;
	for (uint32_t p = 0; p < st->item_cap; p++) {
		d2_scene_item_t *it = &st->items[(idx + p) & mask];
		if (it->used && !it->tombstone && it->id == id) {
			d2_scene_item_free_payload(it);
			it->gl_idx = -1;
			return it;
		}
		if (it->tombstone && !tomb)
			tomb = it;
		if (!it->used && !it->tombstone) {
			d2_scene_item_t *dst = tomb ? tomb : it;
			if (dst->tombstone) st->item_tombstones--;
			memset(dst, 0, sizeof *dst);
			dst->used = true;
			dst->id = id;
			dst->gl_idx = -1;
			st->item_count++;
			return dst;
		}
	}
	return NULL;
}

static void
d2_item_remove (d2_state_t *st, uint32_t id)
{
	if (!st->items || st->item_cap == 0) return;
	uint32_t mask = st->item_cap - 1;
	uint32_t idx = d2_hash_u32(id) & mask;
	for (uint32_t p = 0; p < st->item_cap; p++) {
		d2_scene_item_t *it = &st->items[(idx + p) & mask];
		if (!it->used && !it->tombstone)
			return;
		if (it->used && !it->tombstone && it->id == id) {
			d2_scene_item_free_payload(it);
			it->used = false;
			it->tombstone = true;
			it->gl_idx = -1;
			st->item_count--;
			st->item_tombstones++;
			return;
		}
	}
}

static void
d2_intersect_clip (bool *has_a, float a[4], const float b[4])
{
	if (b[2] <= 0.0f || b[3] <= 0.0f)
		return;
	if (!*has_a) {
		a[0] = b[0]; a[1] = b[1]; a[2] = b[2]; a[3] = b[3];
		*has_a = true;
		return;
	}
	float x1 = a[0] > b[0] ? a[0] : b[0];
	float y1 = a[1] > b[1] ? a[1] : b[1];
	float x2 = (a[0] + a[2]) < (b[0] + b[2]) ? (a[0] + a[2]) : (b[0] + b[2]);
	float y2 = (a[1] + a[3]) < (b[1] + b[3]) ? (a[1] + a[3]) : (b[1] + b[3]);
	a[0] = x1;
	a[1] = y1;
	a[2] = x2 > x1 ? (x2 - x1) : 0.0001f;
	a[3] = y2 > y1 ? (y2 - y1) : 0.0001f;
}

static d2_world_xform_t
d2_resolve_group (const d2_state_t *st, uint32_t gid)
{
	d2_world_xform_t out = { 0.0f, 0.0f, 1.0f, 1.0f, false, {0,0,0,0}, 0, true };
	if (gid == 0) return out;
	const d2_group_t *chain[64];
	int depth = 0;
	uint32_t cur = gid;
	while (cur != 0 && depth < 64) {
		const d2_group_t *g = d2_group_find(st, cur);
		if (!g) break;
		chain[depth++] = g;
		cur = g->parent_id;
	}
	for (int i = depth - 1; i >= 0; i--) {
		const d2_group_t *g = chain[i];
		if (!g->visible) {
			out.visible = false;
			out.opacity = 0.0f;
			return out;
		}
		if (g->clip[2] > 0.0f && g->clip[3] > 0.0f) {
			float gc[4] = {
				out.tx + g->clip[0] * out.scale,
				out.ty + g->clip[1] * out.scale,
				g->clip[2] * out.scale,
				g->clip[3] * out.scale
			};
			d2_intersect_clip(&out.has_clip, out.clip, gc);
		}
		out.tx += g->tx * out.scale;
		out.ty += g->ty * out.scale;
		out.scale *= (g->scale > 0.001f ? g->scale : 1.0f);
		out.opacity *= g->opacity;
		out.z_off += g->z_index;
	}
	return out;
}

static int
d2_cmp_draw_ref (const void *a, const void *b)
{
	const d2_draw_ref_t *ra = (const d2_draw_ref_t *) a;
	const d2_draw_ref_t *rb = (const d2_draw_ref_t *) b;
	if (ra->eff_z != rb->eff_z)
		return (ra->eff_z < rb->eff_z) ? -1 : 1;
	if (ra->kind != rb->kind)
		return (ra->kind < rb->kind) ? -1 : 1;
	if (ra->order != rb->order)
		return (ra->order < rb->order) ? -1 : 1;
	return (ra->id < rb->id) ? -1 : (ra->id > rb->id ? 1 : 0);
}

static uint32_t
d2_read_u32 (const uint8_t *p)
{
	return ((uint32_t) p[0])
	     | ((uint32_t) p[1] << 8)
	     | ((uint32_t) p[2] << 16)
	     | ((uint32_t) p[3] << 24);
}

static void
d2_unpack_rgba_u32 (uint32_t c, float out[4])
{
	const float inv = 1.0f / 255.0f;
	out[0] = (float) (c & 0xffu) * inv;
	out[1] = (float) ((c >> 8) & 0xffu) * inv;
	out[2] = (float) ((c >> 16) & 0xffu) * inv;
	out[3] = (float) ((c >> 24) & 0xffu) * inv;
}

static bool
d2_can_patch_item (const d2_state_t *st, const d2_scene_item_t *ex,
                   d2_sitem_kind_t kind, uint32_t gid, int32_t z, uint32_t order,
                   bool struct_dirty)
{
	if (!ex || struct_dirty || !st->uploaded_scene_mode)
		return false;
	if (st->structure_gen != st->uploaded_structure_gen)
		return false;
	if (ex->gl_idx < 0 || ex->kind != kind
	    || ex->group_id != gid || ex->z != z || ex->order != order)
		return false;
	if (st->patch_count < D2_MAX_PATCHES)
		return true;
	for (int i = 0; i < st->patch_count; i++) {
		if (st->patches[i].id == ex->id)
			return true;
	}
	return false;
}

static void
d2_record_patch (d2_state_t *st, d2_sitem_kind_t kind, int32_t gl_idx, uint32_t id)
{
	for (int i = 0; i < st->patch_count; i++) {
		if (st->patches[i].id == id) {
			st->patches[i].kind = kind;
			st->patches[i].gl_idx = gl_idx;
			return;
		}
	}
	if (st->patch_count < D2_MAX_PATCHES) {
		st->patches[st->patch_count].kind = kind;
		st->patches[st->patch_count].gl_idx = gl_idx;
		st->patches[st->patch_count].id = id;
		st->patch_count++;
	}
}

static void
d2_store_scene_shape (d2_state_t *st, uint32_t id, uint32_t gid, int32_t z,
                      uint32_t order, const float shape[32],
                      bool *struct_dirty, bool *patch_dirty)
{
	d2_scene_item_t *ex = d2_item_find(st, id);
	if (d2_can_patch_item(st, ex, D2_SITEM_SHAPE, gid, z, order, *struct_dirty)) {
		memcpy(ex->shape, shape, 32u * sizeof(float));
		d2_record_patch(st, D2_SITEM_SHAPE, ex->gl_idx, id);
		*patch_dirty = true;
		return;
	}
	d2_scene_item_t *it = d2_item_upsert(st, id);
	if (it) {
		it->group_id = gid;
		it->z = z;
		it->order = order;
		it->kind = D2_SITEM_SHAPE;
		memcpy(it->shape, shape, 32u * sizeof(float));
		*struct_dirty = true;
		st->patch_count = 0;
	}
}

static void
d2_store_scene_text (d2_state_t *st, uint32_t id, uint32_t gid, int32_t z,
                     uint32_t order, float x, float y, float size,
                     int align, uint32_t tflags, const float rgba[4],
                     const float clip[4], const char *txt, uint32_t txt_len,
                     const char *fam, uint32_t fam_len,
                     bool *struct_dirty, bool *patch_dirty)
{
	d2_scene_item_t *ex = d2_item_find(st, id);
	bool patched = d2_can_patch_item(st, ex, D2_SITEM_TEXT, gid, z, order, *struct_dirty);
	d2_scene_item_t *it = NULL;
	if (patched) {
		d2_scene_item_free_payload(ex);
		it = ex;
	} else {
		it = d2_item_upsert(st, id);
	}
	if (!it)
		return;
	it->group_id = gid;
	it->z = z;
	it->order = order;
	it->kind = D2_SITEM_TEXT;
	memset(&it->text, 0, sizeof it->text);
	it->text.x = x;
	it->text.y = y;
	it->text.size = size;
	it->text.align = align;
	it->text.flags = tflags;
	memcpy(it->text.rgba, rgba, 4u * sizeof(float));
	memcpy(it->text.clip, clip, 4u * sizeof(float));
	it->text.text = malloc((size_t) txt_len + 1u);
	if (it->text.text) {
		if (txt_len > 0) memcpy(it->text.text, txt, txt_len);
		it->text.text[txt_len] = '\0';
	}
	size_t fc = fam_len < sizeof(it->text.family) - 1
		? fam_len : sizeof(it->text.family) - 1;
	if (fc > 0) memcpy(it->text.family, fam, fc);
	it->text.family[fc] = '\0';
	if (patched) {
		d2_record_patch(st, D2_SITEM_TEXT, it->gl_idx, id);
		*patch_dirty = true;
	} else {
		*struct_dirty = true;
		st->patch_count = 0;
	}
}

static bool
d2_apply_scene_ops (d2_state_t *st,
                    const uint8_t *ops, size_t ops_len,
                    const float *floats, size_t float_len,
                    const char *strings, size_t str_len,
                    char *err_buf, size_t err_cap)
{
	egfx_pmutex_lock(&st->mu);
	bool struct_dirty = false;
	bool xform_dirty = false;
	bool patch_dirty = false;
	size_t pos = 0;
	while (pos < ops_len) {
		uint8_t op = ops[pos++];
		switch (op) {
		case D2_OP_CLEAR:
			d2_scene_clear_locked(st);
			struct_dirty = true;
			xform_dirty = true;
			st->patch_count = 0;
			break;
		case D2_OP_SET_BG: {
			if (pos + 4 > ops_len) goto bad_eof;
			uint32_t foff = d2_read_u32(ops + pos); pos += 4;
			if ((size_t) foff + 4 > float_len) goto bad_float;
			st->scene_has_bg = true;
			st->scene_bg[0] = floats[foff + 0];
			st->scene_bg[1] = floats[foff + 1];
			st->scene_bg[2] = floats[foff + 2];
			st->scene_bg[3] = floats[foff + 3];
			xform_dirty = true;
			break;
		}
		case D2_OP_UPSERT_GROUP: {
			if (pos + 20 > ops_len) goto bad_eof;
			uint32_t gid    = d2_read_u32(ops + pos); pos += 4;
			uint32_t parent = d2_read_u32(ops + pos); pos += 4;
			int32_t  z      = (int32_t) d2_read_u32(ops + pos); pos += 4;
			uint32_t gflags = d2_read_u32(ops + pos); pos += 4;
			uint32_t foff   = d2_read_u32(ops + pos); pos += 4;
			if ((size_t) foff + 8 > float_len) goto bad_float;
			bool vis = (gflags & 1u) != 0;
			d2_group_t *existing = d2_group_find(st, gid);
			d2_group_t *g = existing ? existing : d2_group_upsert(st, gid);
			if (g) {
				if (!existing
				    || g->parent_id != parent
				    || g->z_index != z
				    || g->visible != vis) {
					struct_dirty = true;
					st->patch_count = 0;
				}
				g->parent_id = parent;
				g->z_index = z;
				g->visible = vis;
				g->tx = floats[foff + 0];
				g->ty = floats[foff + 1];
				g->scale = floats[foff + 2] > 0.001f ? floats[foff + 2] : 1.0f;
				g->opacity = floats[foff + 3];
				g->clip[0] = floats[foff + 4];
				g->clip[1] = floats[foff + 5];
				g->clip[2] = floats[foff + 6];
				g->clip[3] = floats[foff + 7];
				xform_dirty = true;
			}
			break;
		}
		case D2_OP_REMOVE_GROUP: {
			if (pos + 4 > ops_len) goto bad_eof;
			uint32_t gid = d2_read_u32(ops + pos); pos += 4;
			d2_group_remove(st, gid);
			struct_dirty = true;
			xform_dirty = true;
			st->patch_count = 0;
			break;
		}
		case D2_OP_UPSERT_SHAPE: {
			if (pos + 20 > ops_len) goto bad_eof;
			uint32_t id    = d2_read_u32(ops + pos); pos += 4;
			uint32_t gid   = d2_read_u32(ops + pos); pos += 4;
			int32_t  z     = (int32_t) d2_read_u32(ops + pos); pos += 4;
			uint32_t order = d2_read_u32(ops + pos); pos += 4;
			uint32_t foff  = d2_read_u32(ops + pos); pos += 4;
			if ((size_t) foff + 32 > float_len) goto bad_float;
			d2_store_scene_shape(st, id, gid, z, order, floats + foff,
			                     &struct_dirty, &patch_dirty);
			break;
		}
		case D2_OP_UPSERT_BOX_COMPACT: {
			if (pos + 32 > ops_len) goto bad_eof;
			uint32_t id         = d2_read_u32(ops + pos); pos += 4;
			uint32_t gid        = d2_read_u32(ops + pos); pos += 4;
			int32_t  z          = (int32_t) d2_read_u32(ops + pos); pos += 4;
			uint32_t order      = d2_read_u32(ops + pos); pos += 4;
			uint32_t bflags     = d2_read_u32(ops + pos); pos += 4;
			uint32_t fill_u32   = d2_read_u32(ops + pos); pos += 4;
			uint32_t stroke_u32 = d2_read_u32(ops + pos); pos += 4;
			uint32_t foff       = d2_read_u32(ops + pos); pos += 4;
			if ((size_t) foff + 4 > float_len) goto bad_float;
			float shape[32];
			memset(shape, 0, sizeof shape);
			size_t fp = (size_t) foff + 4u;
			float rad = 0.0f, lw = 0.0f;
			if (bflags & D2_BOX_FLAG_RADIUS) {
				if (fp + 1 > float_len) goto bad_float;
				rad = floats[fp++];
			}
			if (bflags & D2_BOX_FLAG_LW) {
				if (fp + 1 > float_len) goto bad_float;
				lw = floats[fp++];
			}
			shape[0]  = (rad > 0.0f) ? 2.0f : 1.0f;
			shape[1]  = floats[foff + 0];
			shape[2]  = floats[foff + 1];
			shape[3]  = floats[foff + 2];
			shape[4]  = floats[foff + 3];
			shape[9]  = rad;
			shape[10] = lw;
			if (bflags & D2_BOX_FLAG_FILL)
				d2_unpack_rgba_u32(fill_u32, shape + 12);
			if (bflags & D2_BOX_FLAG_STROKE)
				d2_unpack_rgba_u32(stroke_u32, shape + 16);
			if (bflags & D2_BOX_FLAG_CLIP) {
				if (fp + 4 > float_len) goto bad_float;
				shape[20] = floats[fp + 0];
				shape[21] = floats[fp + 1];
				shape[22] = floats[fp + 2];
				shape[23] = floats[fp + 3];
			}
			d2_store_scene_shape(st, id, gid, z, order, shape,
			                     &struct_dirty, &patch_dirty);
			break;
		}
		case D2_OP_UPSERT_SHADOW_COMPACT: {
			if (pos + 24 > ops_len) goto bad_eof;
			uint32_t id      = d2_read_u32(ops + pos); pos += 4;
			uint32_t gid     = d2_read_u32(ops + pos); pos += 4;
			int32_t  z       = (int32_t) d2_read_u32(ops + pos); pos += 4;
			uint32_t order   = d2_read_u32(ops + pos); pos += 4;
			uint32_t col_u32 = d2_read_u32(ops + pos); pos += 4;
			uint32_t foff    = d2_read_u32(ops + pos); pos += 4;
			if ((size_t) foff + 7 > float_len) goto bad_float;
			float shape[32];
			memset(shape, 0, sizeof shape);
			shape[0] = 9.0f;
			shape[1] = floats[foff + 0];
			shape[2] = floats[foff + 1];
			shape[3] = floats[foff + 2];
			shape[4] = floats[foff + 3];
			shape[5] = floats[foff + 4];
			shape[6] = floats[foff + 5];
			shape[9] = floats[foff + 6];
			d2_unpack_rgba_u32(col_u32, shape + 12);
			d2_store_scene_shape(st, id, gid, z, order, shape,
			                     &struct_dirty, &patch_dirty);
			break;
		}
		case D2_OP_UPSERT_TEXT: {
			if (pos + 44 > ops_len) goto bad_eof;
			uint32_t id      = d2_read_u32(ops + pos); pos += 4;
			uint32_t gid     = d2_read_u32(ops + pos); pos += 4;
			int32_t  z       = (int32_t) d2_read_u32(ops + pos); pos += 4;
			uint32_t order   = d2_read_u32(ops + pos); pos += 4;
			uint32_t align   = d2_read_u32(ops + pos); pos += 4;
			uint32_t tflags  = d2_read_u32(ops + pos); pos += 4;
			uint32_t foff    = d2_read_u32(ops + pos); pos += 4;
			uint32_t txt_off = d2_read_u32(ops + pos); pos += 4;
			uint32_t txt_len = d2_read_u32(ops + pos); pos += 4;
			uint32_t fam_off = d2_read_u32(ops + pos); pos += 4;
			uint32_t fam_len = d2_read_u32(ops + pos); pos += 4;
			if ((size_t) foff + 11 > float_len) goto bad_float;
			if ((size_t) txt_off + txt_len > str_len
			    || (size_t) fam_off + fam_len > str_len)
				goto bad_str;
			d2_store_scene_text(st, id, gid, z, order,
			                    floats[foff + 0], floats[foff + 1], floats[foff + 2],
			                    (int) align, tflags,
			                    floats + foff + 3, floats + foff + 7,
			                    strings + txt_off, txt_len,
			                    strings + fam_off, fam_len,
			                    &struct_dirty, &patch_dirty);
			break;
		}
		case D2_OP_UPSERT_TEXT_COMPACT: {
			if (pos + 48 > ops_len) goto bad_eof;
			uint32_t id       = d2_read_u32(ops + pos); pos += 4;
			uint32_t gid      = d2_read_u32(ops + pos); pos += 4;
			int32_t  z        = (int32_t) d2_read_u32(ops + pos); pos += 4;
			uint32_t order    = d2_read_u32(ops + pos); pos += 4;
			uint32_t align    = d2_read_u32(ops + pos); pos += 4;
			uint32_t tflags_x = d2_read_u32(ops + pos); pos += 4;
			uint32_t rgba_u32 = d2_read_u32(ops + pos); pos += 4;
			uint32_t foff     = d2_read_u32(ops + pos); pos += 4;
			uint32_t txt_off  = d2_read_u32(ops + pos); pos += 4;
			uint32_t txt_len  = d2_read_u32(ops + pos); pos += 4;
			uint32_t fam_off  = d2_read_u32(ops + pos); pos += 4;
			uint32_t fam_len  = d2_read_u32(ops + pos); pos += 4;
			bool has_clip = (tflags_x & D2_TEXT_FLAG_HAS_CLIP) != 0;
			uint32_t tflags = tflags_x & ~D2_TEXT_FLAG_HAS_CLIP;
			if ((size_t) foff + (has_clip ? 7u : 3u) > float_len) goto bad_float;
			if ((size_t) txt_off + txt_len > str_len
			    || (size_t) fam_off + fam_len > str_len)
				goto bad_str;
			float rgba[4], clip[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
			d2_unpack_rgba_u32(rgba_u32, rgba);
			if (has_clip) {
				clip[0] = floats[foff + 3];
				clip[1] = floats[foff + 4];
				clip[2] = floats[foff + 5];
				clip[3] = floats[foff + 6];
			}
			d2_store_scene_text(st, id, gid, z, order,
			                    floats[foff + 0], floats[foff + 1], floats[foff + 2],
			                    (int) align, tflags, rgba, clip,
			                    strings + txt_off, txt_len,
			                    strings + fam_off, fam_len,
			                    &struct_dirty, &patch_dirty);
			break;
		}
		case D2_OP_UPSERT_IMAGE: {
			if (pos + 28 > ops_len) goto bad_eof;
			uint32_t id       = d2_read_u32(ops + pos); pos += 4;
			uint32_t gid      = d2_read_u32(ops + pos); pos += 4;
			int32_t  z        = (int32_t) d2_read_u32(ops + pos); pos += 4;
			uint32_t order    = d2_read_u32(ops + pos); pos += 4;
			uint32_t foff     = d2_read_u32(ops + pos); pos += 4;
			uint32_t path_off = d2_read_u32(ops + pos); pos += 4;
			uint32_t path_len = d2_read_u32(ops + pos); pos += 4;
			if ((size_t) foff + 10 > float_len) goto bad_float;
			if ((size_t) path_off + path_len > str_len) goto bad_str;
			d2_scene_item_t *ex = d2_item_find(st, id);
			bool patched = d2_can_patch_item(st, ex, D2_SITEM_IMAGE, gid, z, order, struct_dirty);
			d2_scene_item_t *it = NULL;
			if (patched) {
				d2_scene_item_free_payload(ex);
				it = ex;
			} else {
				it = d2_item_upsert(st, id);
			}
			if (it) {
				it->group_id = gid;
				it->z = z;
				it->order = order;
				it->kind = D2_SITEM_IMAGE;
				memset(&it->image, 0, sizeof it->image);
				it->image.x = floats[foff + 0];
				it->image.y = floats[foff + 1];
				it->image.w = floats[foff + 2];
				it->image.h = floats[foff + 3];
				it->image.radius = floats[foff + 4];
				it->image.opacity = floats[foff + 5];
				it->image.clip[0] = floats[foff + 6];
				it->image.clip[1] = floats[foff + 7];
				it->image.clip[2] = floats[foff + 8];
				it->image.clip[3] = floats[foff + 9];
				it->image.is_rgba = false;
				it->image.path = malloc((size_t) path_len + 1u);
				if (it->image.path) {
					if (path_len > 0) memcpy(it->image.path, strings + path_off, path_len);
					it->image.path[path_len] = '\0';
					it->image.hash = d2_hash_bytes((const uint8_t *) it->image.path, path_len, 0);
				}
				if (patched) {
					d2_record_patch(st, D2_SITEM_IMAGE, it->gl_idx, id);
					patch_dirty = true;
				} else {
					struct_dirty = true;
					st->patch_count = 0;
				}
			}
			break;
		}
		case D2_OP_REMOVE_ITEM: {
			if (pos + 4 > ops_len) goto bad_eof;
			uint32_t id = d2_read_u32(ops + pos); pos += 4;
			d2_item_remove(st, id);
			struct_dirty = true;
			st->patch_count = 0;
			break;
		}
		default:
			egfx_pmutex_unlock(&st->mu);
			snprintf(err_buf, err_cap, "Unknown scene opcode: %u", (unsigned) op);
			return false;
		}
	}
	st->scene_mode = true;
	st->scene_gen++;
	if (struct_dirty) {
		st->structure_gen++;
		st->patch_count = 0;
	} else if (patch_dirty) {
		st->patch_gen++;
	}
	if (xform_dirty || struct_dirty) st->xform_gen++;
	egfx_pmutex_unlock(&st->mu);
	if (st->host && st->host->request_redraw)
		st->host->request_redraw(st->surf);
	return true;

bad_eof:
	egfx_pmutex_unlock(&st->mu);
	snprintf(err_buf, err_cap, "Truncated scene-apply opcode stream");
	return false;
bad_float:
	egfx_pmutex_unlock(&st->mu);
	snprintf(err_buf, err_cap, "scene-apply float offset out of bounds");
	return false;
bad_str:
	egfx_pmutex_unlock(&st->mu);
	snprintf(err_buf, err_cap, "scene-apply string offset out of bounds");
	return false;
}

/* -------------------------------------------------------------------------
   GPU Lifecycle & Rendering (Zero OpenGL)
   ------------------------------------------------------------------------- */

static void *
d2_create (egfx_surface_t *surf, const egfx_host_api_t *host,
           const egfx_gpu_desc_t *gpu, const char *init_args)
{
	(void) init_args;
	if (!gpu)
		return NULL;
	d2_state_t *st = calloc(1, sizeof *st);
	if (!st)
		return NULL;
	st->surf = surf;
	st->host = host;
	egfx_pmutex_init(&st->mu);

	st->gpu = egfx_gpu_2d_create(gpu, k_font8x8);
	if (!st->gpu) {
		egfx_pmutex_destroy(&st->mu);
		free(st);
		return NULL;
	}
	return st;
}

static void
d2_resize (void *user, int phys_w, int phys_h, double scale)
{
	(void) scale;
	d2_state_t *st = (d2_state_t *) user;
	if (st && st->gpu)
		egfx_gpu_2d_resize(st->gpu, phys_w, phys_h);
}

static bool
d2_needs_redraw (void *user)
{
	d2_state_t *st = (d2_state_t *) user;
	if (!st) return false;
	egfx_pmutex_lock(&st->mu);
	uint64_t g = st->scene_mode ? st->scene_gen : st->active_gen;
	bool dirty = (g != st->uploaded_gen || st->scene_mode != st->uploaded_scene_mode);
	egfx_pmutex_unlock(&st->mu);
	return dirty;
}

static void
d2_upload_shape_tex (d2_state_t *st, const float *packed, int count)
{
	st->draw_instance_count = count;
	if (st->gpu)
		egfx_gpu_2d_upload_shapes(st->gpu, packed, count);
}

static void
d2_upload_group_tex (d2_state_t *st, const d2_world_xform_t *groups, int count)
{
	if (!st->gpu || count <= 0 || !groups)
		return;
	float stack_buf[64 * 8];
	float *buf = (count <= 64) ? stack_buf : malloc((size_t) count * 8u * sizeof(float));
	if (!buf)
		return;
	for (int i = 0; i < count; i++) {
		const d2_world_xform_t *xf = &groups[i];
		float *dst = buf + (size_t) i * 8u;
		dst[0] = xf->tx;
		dst[1] = xf->ty;
		dst[2] = xf->scale;
		dst[3] = xf->visible ? xf->opacity : 0.0f;
		if (xf->has_clip) {
			dst[4] = xf->clip[0];
			dst[5] = xf->clip[1];
			dst[6] = xf->clip[2];
			dst[7] = xf->clip[3];
		} else {
			dst[4] = 0.0f; dst[5] = 0.0f; dst[6] = 0.0f; dst[7] = 0.0f;
		}
	}
	egfx_gpu_2d_upload_groups(st->gpu, buf, count);
	if (buf != stack_buf)
		free(buf);
}

static void
d2_draw_shapes_slice (d2_state_t *st, int phys_w, int phys_h, float scale,
                      int base_idx, int count)
{
	if (!st->gpu || count <= 0)
		return;
	egfx_gpu_2d_draw_shapes(st->gpu, phys_w, phys_h, scale, base_idx, count);
}

static void
d2_draw_images_slice (d2_state_t *st, int phys_w, int phys_h, float scale,
                      const d2_image_t *images, int start, int count, bool use_groups)
{
	if (!st->gpu || !images || count <= 0)
		return;
	float vp_w = (float) phys_w / scale;
	float vp_h = (float) phys_h / scale;

	for (int i = start; i < start + count; i++) {
		const d2_image_t *im = &images[i];
		if (im->w <= 0.0f || im->h <= 0.0f || im->opacity <= 0.001f)
			continue;
		float tx = 0.0f, ty = 0.0f, sc = 1.0f, gop = 1.0f;
		const d2_world_xform_t *xf = NULL;
		if (use_groups && st->gl_groups && im->group_slot >= 0 && im->group_slot < st->gl_group_count) {
			xf = &st->gl_groups[im->group_slot];
			if (!xf->visible || xf->opacity <= 0.001f)
				continue;
			tx = xf->tx; ty = xf->ty; sc = xf->scale; gop = xf->opacity;
		}
		float wx = im->x * sc + tx;
		float wy = im->y * sc + ty;
		float ww = im->w * sc;
		float wh = im->h * sc;
		float wop = im->opacity * gop;
		if (wop <= 0.001f)
			continue;

		bool hc = (im->clip[2] > 0.0f && im->clip[3] > 0.0f);
		float c[4] = {
			hc ? im->clip[0] * sc + tx : 0.0f,
			hc ? im->clip[1] * sc + ty : 0.0f,
			hc ? im->clip[2] * sc : 0.0f,
			hc ? im->clip[3] * sc : 0.0f
		};
		if (xf && xf->has_clip)
			d2_intersect_clip(&hc, c, xf->clip);

		float vl = 0.0f, vt = 0.0f, vr = vp_w, vb = vp_h;
		if (hc) {
			if (c[2] <= 0.001f || c[3] <= 0.001f) continue;
			if (c[0] > vl) vl = c[0];
			if (c[1] > vt) vt = c[1];
			if (c[0] + c[2] < vr) vr = c[0] + c[2];
			if (c[1] + c[3] < vb) vb = c[1] + c[3];
			if (vr <= vl || vb <= vt) continue;
		}
		if (wx + ww < vl || wx > vr || wy + wh < vt || wy > vb)
			continue;

		d2_img_cache_t *entry = d2_get_image_tex(st, im);
		if (!entry || !entry->tex)
			continue;
		float rect[4] = { wx, wy, ww, wh };
		float clip[4] = {
			hc ? c[0] : 0.0f, hc ? c[1] : 0.0f,
			hc ? c[2] : 0.0f, hc ? c[3] : 0.0f
		};
		egfx_gpu_2d_draw_image(st->gpu, entry->tex, phys_w, phys_h, scale,
		                       rect, im->radius > 0.0f ? im->radius * sc : 0.0f,
		                       wop, clip);
	}
}

static void
d2_draw_labels_slice (d2_state_t *st, int phys_w, int phys_h, float scale,
                      const d2_label_t *labels, int start, int count, bool use_groups)
{
	if (!st->gpu || !labels || count <= 0)
		return;
	float vp_w = (float) phys_w / scale;
	float vp_h = (float) phys_h / scale;

	int inst_n = 0;
	for (int attempt = 0; attempt < 2; attempt++) {
		uint64_t start_epoch = st->atlas_epoch;
		inst_n = 0;
		bool restarted = false;

		for (int i = start; i < start + count; i++) {
			const d2_label_t *lb = &labels[i];
			if (!lb->text || !lb->text[0] || lb->rgba[3] <= 0.001f)
				continue;
			float tx = 0.0f, ty = 0.0f, sc = 1.0f, gop = 1.0f;
			const d2_world_xform_t *xf = NULL;
			if (use_groups && st->gl_groups && lb->group_slot >= 0 && lb->group_slot < st->gl_group_count) {
				xf = &st->gl_groups[lb->group_slot];
				if (!xf->visible || xf->opacity <= 0.001f)
					continue;
				tx = xf->tx; ty = xf->ty; sc = xf->scale; gop = xf->opacity;
			}
			float wa = lb->rgba[3] * gop;
			if (wa <= 0.001f)
				continue;

			float wx = lb->x * sc + tx;
			float wy = lb->y * sc + ty;
			float wsz = (lb->size > 4.0f ? lb->size : 13.0f) * sc;

			bool hc = (lb->clip[2] > 0.0f && lb->clip[3] > 0.0f);
			float c[4] = {
				hc ? lb->clip[0] * sc + tx : 0.0f,
				hc ? lb->clip[1] * sc + ty : 0.0f,
				hc ? lb->clip[2] * sc : 0.0f,
				hc ? lb->clip[3] * sc : 0.0f
			};
			if (xf && xf->has_clip)
				d2_intersect_clip(&hc, c, xf->clip);

			float vl = 0.0f, vt = 0.0f, vr = vp_w, vb = vp_h;
			if (hc) {
				if (c[2] <= 0.001f || c[3] <= 0.001f) continue;
				if (c[0] > vl) vl = c[0];
				if (c[1] > vt) vt = c[1];
				if (c[0] + c[2] < vr) vr = c[0] + c[2];
				if (c[1] + c[3] < vb) vb = c[1] + c[3];
				if (vr <= vl || vb <= vt) continue;
			}

			/* Pre-atlas conservative culling: skip offscreen labels before native
			   rasterization so scrollable documents never thrash the 2048x2048 atlas. */
			int halign = lb->align & 0x0F;
			int valign = (lb->align >> 4) & 0x0F;
			float max_h = wsz * 2.5f + 16.0f;
			float est_y0 = (valign == 0) ? wy : (wy - max_h);
			float est_y1 = (valign == 2) ? wy : (wy + max_h);
			if (est_y1 < vt || est_y0 > vb)
				continue;
			if (halign == 0 && wx > vr)
				continue;
			if (halign == 2 && wx < vl)
				continue;

			float phys_sz = wsz * scale;
			d2_atlas_entry_t *entry = d2_atlas_get(st, lb->text, lb->family, phys_sz, lb->flags);
			if (st->atlas_epoch != start_epoch && attempt == 0) {
				restarted = true;
				break;
			}
			if (!entry)
				continue;
			float lw = (float) entry->phys_w / scale;
			float lh = (float) entry->phys_h / scale;
			float lx = wx;
			float ly = wy;
			if (halign == 1)      lx -= lw * 0.5f;
			else if (halign == 2) lx -= lw;
			if (valign == 1)      ly -= lh * 0.5f;
			else if (valign == 2) ly -= lh;

			if (lx + lw < vl || lx > vr || ly + lh < vt || ly > vb)
				continue;

			if (inst_n >= st->label_inst_cap) {
				int ncap = st->label_inst_cap ? st->label_inst_cap * 2 : 128;
				while (ncap <= inst_n) ncap *= 2;
				float *nb = realloc(st->label_inst_buf, (size_t) ncap * 16u * sizeof(float));
				if (!nb) break;
				st->label_inst_buf = nb;
				st->label_inst_cap = ncap;
			}
			float *dst = st->label_inst_buf + (size_t) inst_n * 16u;
			dst[0]  = lx;
			dst[1]  = ly;
			dst[2]  = lw;
			dst[3]  = lh;
			dst[4]  = entry->u0;
			dst[5]  = entry->v0;
			dst[6]  = entry->is_color ? -entry->du : entry->du;
			dst[7]  = entry->dv;
			dst[8]  = lb->rgba[0];
			dst[9]  = lb->rgba[1];
			dst[10] = lb->rgba[2];
			dst[11] = wa;
			dst[12] = hc ? c[0] : 0.0f;
			dst[13] = hc ? c[1] : 0.0f;
			dst[14] = hc ? c[2] : 0.0f;
			dst[15] = hc ? c[3] : 0.0f;
			inst_n++;
		}
		if (!restarted)
			break;
	}

	if (inst_n <= 0)
		return;
	egfx_gpu_2d_draw_labels(st->gpu, phys_w, phys_h, scale,
	                        st->label_inst_buf, inst_n);
}

static void
d2_refresh_scene_groups (d2_state_t *st)
{
	/* O(groups) fast path when only group tx/ty/scale/opacity/clip or bg changed:
	   zero item traversal, zero qsort, zero string cloning, zero u_cmds upload. */
	egfx_pmutex_lock(&st->mu);
	uint64_t gen = st->scene_gen;
	uint64_t xgen = st->xform_gen;
	bool has_bg = st->scene_has_bg;
	float bg[4] = { st->scene_bg[0], st->scene_bg[1], st->scene_bg[2], st->scene_bg[3] };
	int gcount = st->gl_group_count;
	for (int s = 1; s < gcount; s++) {
		st->gl_groups[s] = d2_resolve_group(st, st->gl_group_ids[s]);
	}
	egfx_pmutex_unlock(&st->mu);

	st->draw_has_clear = has_bg;
	if (has_bg) memcpy(st->draw_clear_rgba, bg, sizeof bg);
	if (st->gl_groups && gcount > 0)
		d2_upload_group_tex(st, st->gl_groups, gcount);

	egfx_pmutex_lock(&st->mu);
	st->uploaded_gen = gen;
	st->uploaded_xform_gen = xgen;
	st->uploaded_scene_mode = true;
	egfx_pmutex_unlock(&st->mu);
}

typedef struct {
	d2_sitem_kind_t kind;
	int32_t gl_idx;
	float shape_row[36];
	d2_label_t label;
	d2_image_t image;
	bool valid;
} d2_gl_patch_work_t;

static void
d2_apply_gl_patches (d2_state_t *st)
{
	/* O(patches) fast path for in-place hover/caret/text/image updates:
	   patches single u_cmds rows or gl_labels/gl_images slots with zero qsort. */
	egfx_pmutex_lock(&st->mu);
	uint64_t gen = st->scene_gen;
	uint64_t pgen = st->patch_gen;
	int n = st->patch_count;
	d2_gl_patch_work_t *work = (n > 0) ? calloc((size_t) n, sizeof *work) : NULL;
	if (work) {
		for (int i = 0; i < n; i++) {
			const d2_patch_t *p = &st->patches[i];
			const d2_scene_item_t *it = d2_item_find(st, p->id);
			if (!it || it->kind != p->kind || p->gl_idx < 0)
				continue;
			work[i].kind = p->kind;
			work[i].gl_idx = p->gl_idx;
			work[i].valid = true;
			if (p->kind == D2_SITEM_SHAPE) {
				int gslot = 0;
				if (it->group_id != 0) {
					const d2_group_t *g = d2_group_find(st, it->group_id);
					if (g && (int) g->gl_slot < st->gl_group_count)
						gslot = (int) g->gl_slot;
				}
				memcpy(work[i].shape_row, it->shape, 32u * sizeof(float));
				work[i].shape_row[32] = (float) gslot;
			} else if (p->kind == D2_SITEM_TEXT) {
				work[i].label = it->text;
				work[i].label.text = NULL;
				if (it->text.text) {
					size_t tl = strlen(it->text.text);
					work[i].label.text = malloc(tl + 1u);
					if (work[i].label.text)
						memcpy(work[i].label.text, it->text.text, tl + 1u);
				}
			} else if (p->kind == D2_SITEM_IMAGE) {
				work[i].image = it->image;
				work[i].image.path = NULL;
				work[i].image.rgba = NULL;
				if (it->image.path) {
					size_t pl = strlen(it->image.path);
					work[i].image.path = malloc(pl + 1u);
					if (work[i].image.path)
						memcpy(work[i].image.path, it->image.path, pl + 1u);
				}
			}
		}
	}
	st->patch_count = 0;
	egfx_pmutex_unlock(&st->mu);

	if (work) {
		for (int i = 0; i < n; i++) {
			if (!work[i].valid) continue;
			int32_t gidx = work[i].gl_idx;
			if (work[i].kind == D2_SITEM_SHAPE) {
				if (st->gpu && gidx >= 0 && gidx < st->draw_instance_count)
					egfx_gpu_2d_patch_shape_row(st->gpu, gidx, work[i].shape_row);
			} else if (work[i].kind == D2_SITEM_TEXT) {
				if (st->gl_labels && gidx >= 0 && gidx < st->gl_label_count) {
					int gslot = st->gl_labels[gidx].group_slot;
					free(st->gl_labels[gidx].text);
					st->gl_labels[gidx] = work[i].label;
					st->gl_labels[gidx].group_slot = gslot;
				} else {
					free(work[i].label.text);
				}
			} else if (work[i].kind == D2_SITEM_IMAGE) {
				if (st->gl_images && gidx >= 0 && gidx < st->gl_image_count) {
					int gslot = st->gl_images[gidx].group_slot;
					free(st->gl_images[gidx].path);
					free(st->gl_images[gidx].rgba);
					st->gl_images[gidx] = work[i].image;
					st->gl_images[gidx].group_slot = gslot;
				} else {
					free(work[i].image.path);
					free(work[i].image.rgba);
				}
			}
		}
		free(work);
	}

	egfx_pmutex_lock(&st->mu);
	st->uploaded_gen = gen;
	st->uploaded_patch_gen = pgen;
	st->uploaded_scene_mode = true;
	egfx_pmutex_unlock(&st->mu);
}

static void
d2_rebuild_scene_gl_cache (d2_state_t *st)
{
	/* Runs on GL thread; snapshots retained items under lock and compiles
	   z-layered draw batches once per structure_gen. */
	egfx_pmutex_lock(&st->mu);
	uint64_t gen = st->scene_gen;
	uint64_t sgen = st->structure_gen;
	uint64_t xgen = st->xform_gen;
	uint64_t pgen = st->patch_gen;
	bool has_bg = st->scene_has_bg;
	float bg[4] = { st->scene_bg[0], st->scene_bg[1], st->scene_bg[2], st->scene_bg[3] };

	/* 1. Assign dense slot 1..G to every live group and resolve once per group. */
	int gcount = 1 + (int) st->group_count;
	d2_world_xform_t *gl_groups = calloc((size_t) gcount, sizeof *gl_groups);
	uint32_t *gl_group_ids = calloc((size_t) gcount, sizeof *gl_group_ids);
	if (gl_groups && gl_group_ids) {
		gl_groups[0] = (d2_world_xform_t){ 0.0f, 0.0f, 1.0f, 1.0f, false, {0,0,0,0}, 0, true };
		gl_group_ids[0] = 0;
		int slot = 1;
		if (st->groups) {
			for (uint32_t i = 0; i < st->group_cap && slot < gcount; i++) {
				d2_group_t *g = &st->groups[i];
				if (!g->used || g->tombstone) continue;
				g->gl_slot = (uint32_t) slot;
				gl_group_ids[slot] = g->id;
				gl_groups[slot] = d2_resolve_group(st, g->id);
				slot++;
			}
		}
		gcount = slot;
	} else {
		free(gl_groups);
		free(gl_group_ids);
		gl_groups = NULL;
		gl_group_ids = NULL;
		gcount = 0;
	}

	uint32_t n = st->item_count;
	d2_draw_ref_t *refs = n > 0 ? malloc((size_t) n * sizeof *refs) : NULL;
	float *tmp_shapes = NULL;
	int shape_n = 0, shape_cap = 0;
	d2_image_t *tmp_images = NULL;
	int img_n = 0, img_cap = 0;
	d2_label_t *tmp_labels = NULL;
	int lbl_n = 0, lbl_cap = 0;
	int ref_n = 0;

	if (st->items) {
		for (uint32_t i = 0; i < st->item_cap; i++) {
			d2_scene_item_t *it = &st->items[i];
			if (!it->used || it->tombstone) continue;
			it->gl_idx = -1;
			if (!refs || !gl_groups) continue;
			int gslot = 0;
			if (it->group_id != 0) {
				const d2_group_t *g = d2_group_find(st, it->group_id);
				if (g && (int) g->gl_slot < gcount)
					gslot = (int) g->gl_slot;
			}
			const d2_world_xform_t *xf = &gl_groups[gslot];
			if (!xf->visible) continue;

			d2_draw_ref_t dr;
			dr.eff_z = it->z + xf->z_off;
			dr.order = it->order;
			dr.id = it->id;
			dr.kind = it->kind;
			dr.payload_idx = -1;
			dr.item_slot = i;
			dr.final_gl_idx = -1;

			if (it->kind == D2_SITEM_SHAPE) {
				if (shape_n >= shape_cap) {
					int nc = shape_cap ? shape_cap * 2 : 64;
					float *na = realloc(tmp_shapes, (size_t) nc * 36u * sizeof(float));
					if (!na) continue;
					tmp_shapes = na; shape_cap = nc;
				}
				float *dst = tmp_shapes + (size_t) shape_n * 36u;
				memcpy(dst, it->shape, 32u * sizeof(float));
				dst[32] = (float) gslot;
				dst[33] = 0.0f; dst[34] = 0.0f; dst[35] = 0.0f;
				dr.payload_idx = shape_n++;
			} else if (it->kind == D2_SITEM_IMAGE) {
				if (img_n >= img_cap) {
					int nc = img_cap ? img_cap * 2 : 16;
					d2_image_t *na = realloc(tmp_images, (size_t) nc * sizeof *na);
					if (!na) continue;
					tmp_images = na; img_cap = nc;
				}
				d2_image_t im = it->image;
				im.group_slot = gslot;
				im.path = NULL; im.rgba = NULL;
				if (it->image.path) {
					size_t pl = strlen(it->image.path);
					im.path = malloc(pl + 1);
					if (im.path) memcpy(im.path, it->image.path, pl + 1);
				}
				tmp_images[img_n] = im;
				dr.payload_idx = img_n++;
			} else if (it->kind == D2_SITEM_TEXT) {
				if (lbl_n >= lbl_cap) {
					int nc = lbl_cap ? lbl_cap * 2 : 64;
					d2_label_t *na = realloc(tmp_labels, (size_t) nc * sizeof *na);
					if (!na) continue;
					tmp_labels = na; lbl_cap = nc;
				}
				d2_label_t lb = it->text;
				lb.group_slot = gslot;
				lb.text = NULL;
				if (it->text.text) {
					size_t tl = strlen(it->text.text);
					lb.text = malloc(tl + 1);
					if (lb.text) memcpy(lb.text, it->text.text, tl + 1);
				}
				tmp_labels[lbl_n] = lb;
				dr.payload_idx = lbl_n++;
			}
			refs[ref_n++] = dr;
		}
	}
	egfx_pmutex_unlock(&st->mu);

	if (ref_n > 1)
		qsort(refs, (size_t) ref_n, sizeof *refs, d2_cmp_draw_ref);

	/* Re-order shapes, images, labels into contiguous z-layer slices. */
	float *ordered_shapes = shape_n > 0 ? malloc((size_t) shape_n * 36u * sizeof(float)) : NULL;
	d2_image_t *ordered_images = img_n > 0 ? calloc((size_t) img_n, sizeof *ordered_images) : NULL;
	d2_label_t *ordered_labels = lbl_n > 0 ? calloc((size_t) lbl_n, sizeof *ordered_labels) : NULL;
	d2_z_batch_t *batches = NULL;
	int batch_n = 0, batch_cap = 0;

	int os = 0, oi = 0, ol = 0;
	int i = 0;
	while (i < ref_n) {
		int32_t z = refs[i].eff_z;
		if (batch_n >= batch_cap) {
			int nc = batch_cap ? batch_cap * 2 : 8;
			d2_z_batch_t *nb = realloc(batches, (size_t) nc * sizeof *nb);
			if (!nb) break;
			batches = nb; batch_cap = nc;
		}
		d2_z_batch_t *b = &batches[batch_n++];
		b->z = z;
		b->shape_start = os;
		b->image_start = oi;
		b->label_start = ol;
		while (i < ref_n && refs[i].eff_z == z) {
			if (refs[i].kind == D2_SITEM_SHAPE && ordered_shapes) {
				memcpy(ordered_shapes + (size_t) os * 36u,
				       tmp_shapes + (size_t) refs[i].payload_idx * 36u,
				       36u * sizeof(float));
				refs[i].final_gl_idx = os++;
			} else if (refs[i].kind == D2_SITEM_IMAGE && ordered_images) {
				ordered_images[oi] = tmp_images[refs[i].payload_idx];
				tmp_images[refs[i].payload_idx].path = NULL;
				tmp_images[refs[i].payload_idx].rgba = NULL;
				refs[i].final_gl_idx = oi++;
			} else if (refs[i].kind == D2_SITEM_TEXT && ordered_labels) {
				ordered_labels[ol] = tmp_labels[refs[i].payload_idx];
				tmp_labels[refs[i].payload_idx].text = NULL;
				refs[i].final_gl_idx = ol++;
			}
			i++;
		}
		b->shape_count = os - b->shape_start;
		b->image_count = oi - b->image_start;
		b->label_count = ol - b->label_start;
	}

	free(tmp_shapes);
	d2_free_images(tmp_images, img_n);
	d2_free_labels(tmp_labels, lbl_n);

	d2_upload_shape_tex(st, ordered_shapes, os);
	free(ordered_shapes);
	if (gl_groups && gcount > 0)
		d2_upload_group_tex(st, gl_groups, gcount);

	free(st->gl_groups);
	free(st->gl_group_ids);
	d2_free_images(st->gl_images, st->gl_image_count);
	d2_free_labels(st->gl_labels, st->gl_label_count);
	free(st->gl_batches);

	st->gl_groups = gl_groups;
	st->gl_group_ids = gl_group_ids;
	st->gl_group_count = gcount;
	st->gl_images = ordered_images;
	st->gl_image_count = oi;
	st->gl_labels = ordered_labels;
	st->gl_label_count = ol;
	st->gl_batches = batches;
	st->gl_batch_count = batch_n;
	st->draw_has_clear = has_bg;
	if (has_bg) memcpy(st->draw_clear_rgba, bg, sizeof bg);

	egfx_pmutex_lock(&st->mu);
	if (st->structure_gen == sgen && refs && st->items) {
		for (int r = 0; r < ref_n; r++) {
			uint32_t slot = refs[r].item_slot;
			if (slot < st->item_cap
			    && st->items[slot].used && !st->items[slot].tombstone
			    && st->items[slot].id == refs[r].id) {
				st->items[slot].gl_idx = refs[r].final_gl_idx;
			}
		}
		if (st->patch_gen == pgen)
			st->patch_count = 0;
	}
	st->uploaded_gen = gen;
	st->uploaded_structure_gen = sgen;
	st->uploaded_xform_gen = xgen;
	st->uploaded_patch_gen = pgen;
	st->uploaded_scene_mode = true;
	egfx_pmutex_unlock(&st->mu);
	free(refs);
}

static bool
d2_render_impl (d2_state_t *st, int phys_w, int phys_h, uint8_t *grab_dst_rgba)
{
	if (!st || !st->gpu || phys_w <= 0 || phys_h <= 0)
		return false;

	egfx_surface_state_t ss;
	st->host->get_surface_state(st->surf, &ss);
	float scale = (float) (ss.scale > 0.0 ? ss.scale : 1.0);

	egfx_pmutex_lock(&st->mu);
	bool scene_mode = st->scene_mode;
	bool mode_changed = (scene_mode != st->uploaded_scene_mode);
	bool need_struct = mode_changed || (st->structure_gen != st->uploaded_structure_gen);
	bool need_xform  = (st->xform_gen != st->uploaded_xform_gen);
	bool need_patch  = (st->patch_gen != st->uploaded_patch_gen);
	uint64_t cur_gen = scene_mode ? st->scene_gen : st->active_gen;
	bool need_upload = (cur_gen != st->uploaded_gen || mode_changed);
	egfx_pmutex_unlock(&st->mu);

	if (scene_mode) {
		if (need_struct) {
			d2_rebuild_scene_gl_cache(st);
		} else {
			if (need_xform)
				d2_refresh_scene_groups(st);
			if (need_patch)
				d2_apply_gl_patches(st);
			else if (need_upload && !need_xform)
				d2_refresh_scene_groups(st);
		}

		float clear_rgba[4];
		if (st->draw_has_clear) {
			clear_rgba[0] = st->draw_clear_rgba[0];
			clear_rgba[1] = st->draw_clear_rgba[1];
			clear_rgba[2] = st->draw_clear_rgba[2];
			clear_rgba[3] = ss.transparent ? st->draw_clear_rgba[3] : 1.0f;
		} else {
			clear_rgba[0] = ss.bg_rgba[0];
			clear_rgba[1] = ss.bg_rgba[1];
			clear_rgba[2] = ss.bg_rgba[2];
			clear_rgba[3] = ss.transparent ? 0.0f : ss.bg_rgba[3];
		}

		if (!egfx_gpu_2d_begin_frame(st->gpu, phys_w, phys_h, clear_rgba,
		                             grab_dst_rgba != NULL))
			return false;
		for (int bi = 0; bi < st->gl_batch_count; bi++) {
			const d2_z_batch_t *b = &st->gl_batches[bi];
			d2_draw_shapes_slice(st, phys_w, phys_h, scale, b->shape_start, b->shape_count);
			d2_draw_images_slice(st, phys_w, phys_h, scale, st->gl_images, b->image_start, b->image_count, true);
			d2_draw_labels_slice(st, phys_w, phys_h, scale, st->gl_labels, b->label_start, b->label_count, true);
		}
		return egfx_gpu_2d_end_frame(st->gpu, grab_dst_rgba, phys_w, phys_h);
	}

	/* Immediate draw-list mode (with GPU-side cached images & labels) */
	float *shape_copy = NULL;
	int shape_n = 0;
	d2_label_t *new_labels = NULL;
	int new_label_n = 0;
	d2_image_t *new_images = NULL;
	int new_image_n = 0;

	egfx_pmutex_lock(&st->mu);
	cur_gen = st->active_gen;
	need_upload = (cur_gen != st->uploaded_gen || st->uploaded_scene_mode);
	if (need_upload) {
		shape_n = st->active_cmd_count;
		if (shape_n > 0 && st->active_floats) {
			shape_copy = malloc((size_t) shape_n * 32u * sizeof(float));
			if (shape_copy)
				memcpy(shape_copy, st->active_floats, (size_t) shape_n * 32u * sizeof(float));
		}
		if (st->active_image_count > 0 && st->active_images) {
			new_image_n = st->active_image_count;
			new_images = d2_clone_images(st->active_images, new_image_n);
		}
		if (st->active_label_count > 0 && st->active_labels) {
			new_label_n = st->active_label_count;
			new_labels = d2_clone_labels(st->active_labels, new_label_n);
		}
	}
	egfx_pmutex_unlock(&st->mu);

	if (need_upload) {
		d2_free_images(st->gl_imm_images, st->gl_imm_image_count);
		d2_free_labels(st->gl_imm_labels, st->gl_imm_label_count);
		st->gl_imm_images = new_images;
		st->gl_imm_image_count = new_images ? new_image_n : 0;
		st->gl_imm_labels = new_labels;
		st->gl_imm_label_count = new_labels ? new_label_n : 0;

		st->draw_has_clear = false;
		int inst_count = 0;
		for (int i = 0; i < shape_n; i++) {
			float *c = shape_copy + (size_t) i * 32u;
			if (shape_copy && (int) (c[0] + 0.5f) == 0) {
				st->draw_has_clear = true;
				st->draw_clear_rgba[0] = c[12];
				st->draw_clear_rgba[1] = c[13];
				st->draw_clear_rgba[2] = c[14];
				st->draw_clear_rgba[3] = c[15];
			} else {
				inst_count++;
			}
		}
		if (inst_count > 0 && shape_copy) {
			float *packed = malloc((size_t) inst_count * 36u * sizeof(float));
			if (packed) {
				int row = 0;
				for (int i = 0; i < shape_n; i++) {
					float *c = shape_copy + (size_t) i * 32u;
					if ((int) (c[0] + 0.5f) == 0) continue;
					float *dst = packed + (size_t) row * 36u;
					memcpy(dst, c, 32u * sizeof(float));
					dst[32] = 0.0f; dst[33] = 0.0f; dst[34] = 0.0f; dst[35] = 0.0f;
					row++;
				}
				d2_upload_shape_tex(st, packed, inst_count);
				free(packed);
			}
		} else {
			d2_upload_shape_tex(st, NULL, 0);
		}
		free(shape_copy);
		if (st->uploaded_scene_mode) {
			d2_world_xform_t id = { 0.0f, 0.0f, 1.0f, 1.0f, false, {0,0,0,0}, 0, true };
			d2_upload_group_tex(st, &id, 1);
		}
		egfx_pmutex_lock(&st->mu);
		st->uploaded_gen = cur_gen;
		st->uploaded_scene_mode = false;
		egfx_pmutex_unlock(&st->mu);
	}

	float clear_rgba[4];
	if (st->draw_has_clear) {
		clear_rgba[0] = st->draw_clear_rgba[0];
		clear_rgba[1] = st->draw_clear_rgba[1];
		clear_rgba[2] = st->draw_clear_rgba[2];
		clear_rgba[3] = ss.transparent ? st->draw_clear_rgba[3] : 1.0f;
	} else {
		clear_rgba[0] = ss.bg_rgba[0];
		clear_rgba[1] = ss.bg_rgba[1];
		clear_rgba[2] = ss.bg_rgba[2];
		clear_rgba[3] = ss.transparent ? 0.0f : ss.bg_rgba[3];
	}

	if (!egfx_gpu_2d_begin_frame(st->gpu, phys_w, phys_h, clear_rgba,
	                             grab_dst_rgba != NULL))
		return false;
	d2_draw_shapes_slice(st, phys_w, phys_h, scale, 0, st->draw_instance_count);
	d2_draw_images_slice(st, phys_w, phys_h, scale, st->gl_imm_images, 0, st->gl_imm_image_count, false);
	d2_draw_labels_slice(st, phys_w, phys_h, scale, st->gl_imm_labels, 0, st->gl_imm_label_count, false);
	return egfx_gpu_2d_end_frame(st->gpu, grab_dst_rgba, phys_w, phys_h);
}

static bool
d2_render (void *user, int phys_w, int phys_h, bool visible)
{
	d2_state_t *st = (d2_state_t *) user;
	if (!st || !visible || phys_w <= 0 || phys_h <= 0)
		return false;
	return d2_render_impl(st, phys_w, phys_h, NULL);
}

static bool
d2_grab_rgba (void *user, int w, int h, uint8_t *dst_rgba)
{
	d2_state_t *st = (d2_state_t *) user;
	if (!st || !dst_rgba || w <= 0 || h <= 0)
		return false;
	return d2_render_impl(st, w, h, dst_rgba);
}

/* -------------------------------------------------------------------------
   Provider RPC Dispatch
   ------------------------------------------------------------------------- */

static double
d2_num (const egfx_val_t *v)
{
	if (!v) return 0.0;
	if (v->kind == EGFX_VAL_DOUBLE) return v->as.d;
	if (v->kind == EGFX_VAL_INT)    return (double) v->as.i;
	return 0.0;
}

static const char *
d2_str (const egfx_val_t *v)
{
	if (!v) return NULL;
	if (v->kind == EGFX_VAL_STRING || v->kind == EGFX_VAL_SYMBOL)
		return v->as.str.ptr;
	if (v->kind == EGFX_VAL_BYTES)
		return (const char *) v->as.bytes.ptr;
	return NULL;
}

static bool
d2_store_shapes (d2_state_t *st, const egfx_val_t *arg, bool immediate,
                 char *err_buf, size_t err_cap)
{
	const float *src = NULL;
	int cmd_count = 0;
	if (arg->kind == EGFX_VAL_FLOAT_ARRAY) {
		cmd_count = (int) (arg->as.f32.len / 32u);
		src = arg->as.f32.ptr;
	} else if (arg->kind != EGFX_VAL_NIL) {
		snprintf(err_buf, err_cap, "egfx-2d shapes argument must be a float vector (32 floats/cmd)");
		return false;
	}
	float *copy = NULL;
	if (cmd_count > 0 && src) {
		copy = malloc((size_t) cmd_count * 32u * sizeof(float));
		if (!copy) {
			snprintf(err_buf, err_cap, "Out of memory");
			return false;
		}
		memcpy(copy, src, (size_t) cmd_count * 32u * sizeof(float));
	}
	egfx_pmutex_lock(&st->mu);
	free(st->staged_floats);
	st->staged_floats = copy;
	st->staged_cmd_count = cmd_count;
	if (immediate) {
		st->scene_mode = false;
		free(st->active_floats);
		st->active_floats = NULL;
		st->active_cmd_count = 0;
		if (cmd_count > 0 && copy) {
			st->active_floats = malloc((size_t) cmd_count * 32u * sizeof(float));
			if (st->active_floats) {
				memcpy(st->active_floats, copy, (size_t) cmd_count * 32u * sizeof(float));
				st->active_cmd_count = cmd_count;
			}
		}
		d2_free_labels(st->active_labels, st->active_label_count);
		st->active_labels = d2_clone_labels(st->staged_labels, st->staged_label_count);
		st->active_label_count = st->active_labels ? st->staged_label_count : 0;
		d2_free_images(st->active_images, st->active_image_count);
		st->active_images = d2_clone_images(st->staged_images, st->staged_image_count);
		st->active_image_count = st->active_images ? st->staged_image_count : 0;
		st->active_gen++;
	}
	egfx_pmutex_unlock(&st->mu);
	if (immediate && st->host && st->host->request_redraw)
		st->host->request_redraw(st->surf);
	return true;
}

static bool
d2_submit_frame (d2_state_t *st, const egfx_val_t *args, size_t nargs,
                 char *err_buf, size_t err_cap)
{
	if (nargs < 4) {
		snprintf(err_buf, err_cap,
		         "submit-frame requires (shapes-fvec meta-ops meta-fvec strings)");
		return false;
	}
	const float *src = NULL;
	int cmd_count = 0;
	if (args[0].kind == EGFX_VAL_FLOAT_ARRAY) {
		cmd_count = (int) (args[0].as.f32.len / 32u);
		src = args[0].as.f32.ptr;
	} else if (args[0].kind != EGFX_VAL_NIL) {
		snprintf(err_buf, err_cap, "submit-frame shapes must be a float vector");
		return false;
	}
	const uint8_t *ops = NULL;
	size_t ops_len = 0;
	if (args[1].kind == EGFX_VAL_BYTES) {
		ops = args[1].as.bytes.ptr;
		ops_len = args[1].as.bytes.len;
	} else if (args[1].kind == EGFX_VAL_STRING) {
		ops = (const uint8_t *) args[1].as.str.ptr;
		ops_len = args[1].as.str.len;
	}
	const float *fl = NULL;
	size_t fl_len = 0;
	if (args[2].kind == EGFX_VAL_FLOAT_ARRAY) {
		fl = args[2].as.f32.ptr;
		fl_len = args[2].as.f32.len;
	}
	const char *sp = "";
	size_t sp_len = 0;
	if (args[3].kind == EGFX_VAL_BYTES) {
		sp = (const char *) args[3].as.bytes.ptr;
		sp_len = args[3].as.bytes.len;
	} else if (args[3].kind == EGFX_VAL_STRING) {
		sp = args[3].as.str.ptr;
		sp_len = args[3].as.str.len;
	}

	float *new_shapes = NULL;
	if (cmd_count > 0 && src) {
		new_shapes = malloc((size_t) cmd_count * 32u * sizeof(float));
		if (!new_shapes) {
			snprintf(err_buf, err_cap, "Out of memory");
			return false;
		}
		memcpy(new_shapes, src, (size_t) cmd_count * 32u * sizeof(float));
	}

	d2_label_t *new_labels = NULL;
	int lbl_n = 0, lbl_cap = 0;
	d2_image_t *new_images = NULL;
	int img_n = 0, img_cap = 0;

	size_t pos = 0;
	while (pos < ops_len) {
		uint8_t op = ops[pos++];
		if (op == D2_IM_OP_LABEL) {
			if (pos + 32 > ops_len) goto bad_eof;
			uint32_t align    = d2_read_u32(ops + pos); pos += 4;
			uint32_t tflags_x = d2_read_u32(ops + pos); pos += 4;
			uint32_t rgba_u32 = d2_read_u32(ops + pos); pos += 4;
			uint32_t foff     = d2_read_u32(ops + pos); pos += 4;
			uint32_t txt_off  = d2_read_u32(ops + pos); pos += 4;
			uint32_t txt_len  = d2_read_u32(ops + pos); pos += 4;
			uint32_t fam_off  = d2_read_u32(ops + pos); pos += 4;
			uint32_t fam_len  = d2_read_u32(ops + pos); pos += 4;
			bool has_clip = (tflags_x & D2_TEXT_FLAG_HAS_CLIP) != 0;
			uint32_t tflags = tflags_x & ~D2_TEXT_FLAG_HAS_CLIP;
			if ((size_t) foff + (has_clip ? 7u : 3u) > fl_len) goto bad_float;
			if ((size_t) txt_off + txt_len > sp_len
			    || (size_t) fam_off + fam_len > sp_len)
				goto bad_str;
			if (txt_len > 0 && lbl_n < D2_MAX_LABELS) {
				if (lbl_n >= lbl_cap) {
					int nc = lbl_cap ? lbl_cap * 2 : 32;
					d2_label_t *na = realloc(new_labels, (size_t) nc * sizeof *na);
					if (!na) goto bad_oom;
					new_labels = na; lbl_cap = nc;
				}
				d2_label_t *lb = &new_labels[lbl_n++];
				memset(lb, 0, sizeof *lb);
				lb->x = fl[foff + 0];
				lb->y = fl[foff + 1];
				lb->size = fl[foff + 2];
				lb->align = (int) align;
				lb->flags = tflags;
				d2_unpack_rgba_u32(rgba_u32, lb->rgba);
				if (has_clip) {
					lb->clip[0] = fl[foff + 3];
					lb->clip[1] = fl[foff + 4];
					lb->clip[2] = fl[foff + 5];
					lb->clip[3] = fl[foff + 6];
				}
				lb->text = malloc((size_t) txt_len + 1u);
				if (lb->text) {
					memcpy(lb->text, sp + txt_off, txt_len);
					lb->text[txt_len] = '\0';
				}
				size_t fc = fam_len < sizeof(lb->family) - 1
					? fam_len : sizeof(lb->family) - 1;
				if (fc > 0) memcpy(lb->family, sp + fam_off, fc);
				lb->family[fc] = '\0';
			}
		} else if (op == D2_IM_OP_IMAGE_FILE) {
			if (pos + 16 > ops_len) goto bad_eof;
			uint32_t iflags   = d2_read_u32(ops + pos); pos += 4;
			uint32_t foff     = d2_read_u32(ops + pos); pos += 4;
			uint32_t path_off = d2_read_u32(ops + pos); pos += 4;
			uint32_t path_len = d2_read_u32(ops + pos); pos += 4;
			bool has_clip = (iflags & 1u) != 0;
			if ((size_t) foff + (has_clip ? 10u : 6u) > fl_len) goto bad_float;
			if ((size_t) path_off + path_len > sp_len) goto bad_str;
			if (path_len > 0 && img_n < D2_MAX_IMAGES) {
				if (img_n >= img_cap) {
					int nc = img_cap ? img_cap * 2 : 16;
					d2_image_t *na = realloc(new_images, (size_t) nc * sizeof *na);
					if (!na) goto bad_oom;
					new_images = na; img_cap = nc;
				}
				d2_image_t *im = &new_images[img_n++];
				memset(im, 0, sizeof *im);
				im->x = fl[foff + 0];
				im->y = fl[foff + 1];
				im->w = fl[foff + 2];
				im->h = fl[foff + 3];
				im->radius = fl[foff + 4];
				im->opacity = fl[foff + 5];
				if (has_clip) {
					im->clip[0] = fl[foff + 6];
					im->clip[1] = fl[foff + 7];
					im->clip[2] = fl[foff + 8];
					im->clip[3] = fl[foff + 9];
				}
				im->is_rgba = false;
				im->path = malloc((size_t) path_len + 1u);
				if (im->path) {
					memcpy(im->path, sp + path_off, path_len);
					im->path[path_len] = '\0';
					im->hash = d2_hash_bytes((const uint8_t *) im->path, path_len, 0);
				}
			}
		} else {
			snprintf(err_buf, err_cap, "Unknown submit-frame meta opcode: %u", (unsigned) op);
			goto fail;
		}
	}

	egfx_pmutex_lock(&st->mu);
	st->scene_mode = false;
	free(st->active_floats);
	st->active_floats = new_shapes;
	st->active_cmd_count = new_shapes ? cmd_count : 0;
	d2_free_labels(st->active_labels, st->active_label_count);
	st->active_labels = new_labels;
	st->active_label_count = lbl_n;
	d2_free_images(st->active_images, st->active_image_count);
	st->active_images = new_images;
	st->active_image_count = img_n;
	st->active_gen++;
	egfx_pmutex_unlock(&st->mu);
	if (st->host && st->host->request_redraw)
		st->host->request_redraw(st->surf);
	return true;

bad_eof:
	snprintf(err_buf, err_cap, "Truncated submit-frame meta stream");
	goto fail;
bad_float:
	snprintf(err_buf, err_cap, "submit-frame float offset out of bounds");
	goto fail;
bad_str:
	snprintf(err_buf, err_cap, "submit-frame string offset out of bounds");
	goto fail;
bad_oom:
	snprintf(err_buf, err_cap, "Out of memory");
fail:
	free(new_shapes);
	d2_free_labels(new_labels, lbl_n);
	d2_free_images(new_images, img_n);
	return false;
}

static bool
d2_call (void *user, const char *method,
         const egfx_val_t *args, size_t nargs,
         egfx_val_t *out_result, char *err_buf, size_t err_cap)
{
	d2_state_t *st = (d2_state_t *) user;
	if (!st || !method)
		return false;

	if (strcmp(method, "submit-frame") == 0) {
		if (!d2_submit_frame(st, args, nargs, err_buf, err_cap))
			return false;
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "scene-apply") == 0) {
		if (nargs < 3) {
			snprintf(err_buf, err_cap, "scene-apply requires (ops-bytes float-vec strings-bytes)");
			return false;
		}
		const uint8_t *ops = NULL;
		size_t ops_len = 0;
		if (args[0].kind == EGFX_VAL_BYTES) {
			ops = args[0].as.bytes.ptr;
			ops_len = args[0].as.bytes.len;
		} else if (args[0].kind == EGFX_VAL_STRING) {
			ops = (const uint8_t *) args[0].as.str.ptr;
			ops_len = args[0].as.str.len;
		}
		const float *fl = NULL;
		size_t fl_len = 0;
		if (args[1].kind == EGFX_VAL_FLOAT_ARRAY) {
			fl = args[1].as.f32.ptr;
			fl_len = args[1].as.f32.len;
		}
		const char *sp = "";
		size_t sp_len = 0;
		if (args[2].kind == EGFX_VAL_BYTES) {
			sp = (const char *) args[2].as.bytes.ptr;
			sp_len = args[2].as.bytes.len;
		} else if (args[2].kind == EGFX_VAL_STRING) {
			sp = args[2].as.str.ptr;
			sp_len = args[2].as.str.len;
		}
		if (!d2_apply_scene_ops(st, ops, ops_len, fl, fl_len, sp, sp_len, err_buf, err_cap))
			return false;
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "scene-stats") == 0) {
		float *res = malloc(3u * sizeof(float));
		if (!res) return false;
		egfx_pmutex_lock(&st->mu);
		res[0] = (float) st->item_count;
		res[1] = (float) st->group_count;
		res[2] = (float) st->scene_gen;
		egfx_pmutex_unlock(&st->mu);
		out_result->kind = EGFX_VAL_FLOAT_ARRAY;
		out_result->as.f32.ptr = res;
		out_result->as.f32.len = 3;
		out_result->owned = true;
		return true;
	}

	if (strcmp(method, "measure-text") == 0) {
		if (nargs < 2) {
			snprintf(err_buf, err_cap, "measure-text requires (text size [family flags])");
			return false;
		}
		const char *txt = d2_str(&args[0]);
		float sz = (float) d2_num(&args[1]);
		const char *fam = (nargs >= 3 && args[2].kind != EGFX_VAL_NIL) ? d2_str(&args[2]) : NULL;
		uint32_t tflags = (nargs >= 4 && args[3].kind != EGFX_VAL_NIL) ? (uint32_t) d2_num(&args[3]) : 0u;
		float w = 0, h = 0, asc = 0, desc = 0;
		if (!egfx_text_measure(txt ? txt : "", sz, fam, tflags, &w, &h, &asc, &desc)) {
			out_result->kind = EGFX_VAL_NIL;
			return true;
		}
		float *res = malloc(4u * sizeof(float));
		if (!res) return false;
		res[0] = w; res[1] = h; res[2] = asc; res[3] = desc;
		out_result->kind = EGFX_VAL_FLOAT_ARRAY;
		out_result->as.f32.ptr = res;
		out_result->as.f32.len = 4;
		out_result->owned = true;
		return true;
	}

	if (strcmp(method, "submit") == 0) {
		if (nargs < 1) {
			snprintf(err_buf, err_cap, "egfx-2d submit requires float vector");
			return false;
		}
		if (!d2_store_shapes(st, &args[0], true, err_buf, err_cap))
			return false;
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "set-shapes") == 0) {
		if (nargs < 1) {
			snprintf(err_buf, err_cap, "egfx-2d set-shapes requires float vector");
			return false;
		}
		if (!d2_store_shapes(st, &args[0], false, err_buf, err_cap))
			return false;
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "clear-labels") == 0) {
		egfx_pmutex_lock(&st->mu);
		d2_free_labels(st->staged_labels, st->staged_label_count);
		st->staged_labels = NULL;
		st->staged_label_count = 0;
		st->staged_label_cap = 0;
		egfx_pmutex_unlock(&st->mu);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "add-label") == 0) {
		if (nargs < 13) {
			snprintf(err_buf, err_cap,
			         "add-label requires (x y size align r g b a cx cy cw ch text [family flags])");
			return false;
		}
		const char *txt = d2_str(&args[12]);
		if (!txt || !txt[0]) {
			out_result->kind = EGFX_VAL_BOOL;
			out_result->as.b = true;
			return true;
		}
		const char *fam = (nargs >= 14 && args[13].kind != EGFX_VAL_NIL)
			? d2_str(&args[13]) : "";
		uint32_t tflags = (nargs >= 15 && args[14].kind != EGFX_VAL_NIL)
			? (uint32_t) d2_num(&args[14]) : 0u;
		egfx_pmutex_lock(&st->mu);
		if (st->staged_label_count < D2_MAX_LABELS) {
			if (st->staged_label_count >= st->staged_label_cap) {
				int ncap = st->staged_label_cap ? st->staged_label_cap * 2 : 32;
				d2_label_t *na = realloc(st->staged_labels, (size_t) ncap * sizeof *na);
				if (na) {
					st->staged_labels = na;
					st->staged_label_cap = ncap;
				}
			}
			if (st->staged_label_count < st->staged_label_cap) {
				d2_label_t *lb = &st->staged_labels[st->staged_label_count++];
				memset(lb, 0, sizeof *lb);
				lb->x = (float) d2_num(&args[0]);
				lb->y = (float) d2_num(&args[1]);
				lb->size = (float) d2_num(&args[2]);
				lb->align = (int) d2_num(&args[3]);
				lb->flags = tflags;
				lb->rgba[0] = (float) d2_num(&args[4]);
				lb->rgba[1] = (float) d2_num(&args[5]);
				lb->rgba[2] = (float) d2_num(&args[6]);
				lb->rgba[3] = (float) d2_num(&args[7]);
				lb->clip[0] = (float) d2_num(&args[8]);
				lb->clip[1] = (float) d2_num(&args[9]);
				lb->clip[2] = (float) d2_num(&args[10]);
				lb->clip[3] = (float) d2_num(&args[11]);
				size_t tl = strlen(txt);
				lb->text = malloc(tl + 1);
				if (lb->text) memcpy(lb->text, txt, tl + 1);
				if (fam && fam[0])
					snprintf(lb->family, sizeof lb->family, "%s", fam);
			}
		}
		egfx_pmutex_unlock(&st->mu);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "clear-images") == 0) {
		egfx_pmutex_lock(&st->mu);
		d2_free_images(st->staged_images, st->staged_image_count);
		st->staged_images = NULL;
		st->staged_image_count = 0;
		st->staged_image_cap = 0;
		egfx_pmutex_unlock(&st->mu);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "add-image") == 0) {
		if (nargs < 11) {
			snprintf(err_buf, err_cap,
			         "add-image requires (x y w h radius opacity cx cy cw ch source [img_w img_h])");
			return false;
		}
		bool has_raw_dims = (nargs >= 13 && args[11].kind != EGFX_VAL_NIL && args[12].kind != EGFX_VAL_NIL);
		int raw_w = has_raw_dims ? (int) d2_num(&args[11]) : 0;
		int raw_h = has_raw_dims ? (int) d2_num(&args[12]) : 0;
		bool is_rgba = (has_raw_dims && raw_w > 0 && raw_h > 0);

		const uint8_t *raw_ptr = NULL;
		size_t raw_len = 0;
		const char *path = NULL;
		if (is_rgba) {
			if (args[10].kind == EGFX_VAL_BYTES) {
				raw_ptr = args[10].as.bytes.ptr;
				raw_len = args[10].as.bytes.len;
			} else if (args[10].kind == EGFX_VAL_STRING) {
				raw_ptr = (const uint8_t *) args[10].as.str.ptr;
				raw_len = args[10].as.str.len;
			}
			size_t need = (size_t) raw_w * (size_t) raw_h * 4u;
			if (!raw_ptr || raw_len < need) {
				snprintf(err_buf, err_cap, "add-image raw RGBA buffer too small");
				return false;
			}
		} else {
			path = d2_str(&args[10]);
			if (!path || !path[0]) {
				out_result->kind = EGFX_VAL_BOOL;
				out_result->as.b = true;
				return true;
			}
		}

		egfx_pmutex_lock(&st->mu);
		if (st->staged_image_count < D2_MAX_IMAGES) {
			if (st->staged_image_count >= st->staged_image_cap) {
				int ncap = st->staged_image_cap ? st->staged_image_cap * 2 : 16;
				d2_image_t *na = realloc(st->staged_images, (size_t) ncap * sizeof *na);
				if (na) {
					st->staged_images = na;
					st->staged_image_cap = ncap;
				}
			}
			if (st->staged_image_count < st->staged_image_cap) {
				d2_image_t *im = &st->staged_images[st->staged_image_count++];
				memset(im, 0, sizeof *im);
				im->x = (float) d2_num(&args[0]);
				im->y = (float) d2_num(&args[1]);
				im->w = (float) d2_num(&args[2]);
				im->h = (float) d2_num(&args[3]);
				im->radius = (float) d2_num(&args[4]);
				im->opacity = (float) d2_num(&args[5]);
				im->clip[0] = (float) d2_num(&args[6]);
				im->clip[1] = (float) d2_num(&args[7]);
				im->clip[2] = (float) d2_num(&args[8]);
				im->clip[3] = (float) d2_num(&args[9]);
				im->is_rgba = is_rgba;
				if (is_rgba) {
					size_t sz = (size_t) raw_w * (size_t) raw_h * 4u;
					im->rgba = malloc(sz);
					if (im->rgba) memcpy(im->rgba, raw_ptr, sz);
					im->src_w = raw_w;
					im->src_h = raw_h;
					uint64_t h = d2_hash_bytes(raw_ptr, sz, 0);
					h ^= (uint64_t) raw_w * 2654435761ULL;
					h ^= (uint64_t) raw_h * 40503ULL;
					im->hash = h;
				} else {
					size_t pl = strlen(path);
					im->path = malloc(pl + 1);
					if (im->path) memcpy(im->path, path, pl + 1);
					im->hash = d2_hash_bytes((const uint8_t *) path, pl, 0);
				}
			}
		}
		egfx_pmutex_unlock(&st->mu);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	if (strcmp(method, "commit") == 0) {
		egfx_pmutex_lock(&st->mu);
		st->scene_mode = false;
		free(st->active_floats);
		st->active_floats = NULL;
		st->active_cmd_count = 0;
		if (st->staged_cmd_count > 0 && st->staged_floats) {
			st->active_floats = malloc((size_t) st->staged_cmd_count * 32u * sizeof(float));
			if (st->active_floats) {
				memcpy(st->active_floats, st->staged_floats,
				       (size_t) st->staged_cmd_count * 32u * sizeof(float));
				st->active_cmd_count = st->staged_cmd_count;
			}
		}
		d2_free_labels(st->active_labels, st->active_label_count);
		st->active_labels = d2_clone_labels(st->staged_labels, st->staged_label_count);
		st->active_label_count = st->active_labels ? st->staged_label_count : 0;
		d2_free_images(st->active_images, st->active_image_count);
		st->active_images = d2_clone_images(st->staged_images, st->staged_image_count);
		st->active_image_count = st->active_images ? st->staged_image_count : 0;
		st->active_gen++;
		egfx_pmutex_unlock(&st->mu);
		if (st->host && st->host->request_redraw)
			st->host->request_redraw(st->surf);
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}

	snprintf(err_buf, err_cap, "Unknown egfx-2d method: %s", method);
	return false;
}

static void
d2_destroy (void *user)
{
	d2_state_t *st = (d2_state_t *) user;
	if (!st) return;
	d2_atlas_reset(st);
	for (int i = 0; i < D2_IMG_CACHE_CAP; i++) {
		if (st->img_cache[i].used)
			free(st->img_cache[i].path);
	}
	if (st->gpu) {
		egfx_gpu_2d_destroy(st->gpu);
		st->gpu = NULL;
	}
	free(st->label_inst_buf);

	d2_scene_clear_locked(st);
	free(st->items);
	free(st->groups);
	free(st->gl_groups);
	free(st->gl_group_ids);
	d2_free_images(st->gl_images, st->gl_image_count);
	d2_free_labels(st->gl_labels, st->gl_label_count);
	free(st->gl_batches);
	d2_free_images(st->gl_imm_images, st->gl_imm_image_count);
	d2_free_labels(st->gl_imm_labels, st->gl_imm_label_count);

	free(st->staged_floats);
	free(st->active_floats);
	d2_free_labels(st->staged_labels, st->staged_label_count);
	d2_free_labels(st->active_labels, st->active_label_count);
	d2_free_images(st->staged_images, st->staged_image_count);
	d2_free_images(st->active_images, st->active_image_count);
	egfx_pmutex_destroy(&st->mu);
	free(st);
}

const egfx_provider_vtable_t egfx_provider_2d_vtable = {
	.abi_version  = EGFX_ABI_VERSION,
	.name         = "egfx-2d",
	.create       = d2_create,
	.resize       = d2_resize,
	.render       = d2_render,
	.needs_redraw = d2_needs_redraw,
	.call         = d2_call,
	.grab_rgba    = d2_grab_rgba,
	.destroy      = d2_destroy,
};
