/* egfx_provider_pixels.c --- Built-in L1 "pixels" provider (pure ABI v2)  -*- c-file-style: "linux" -*-
   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#endif

typedef unsigned int GLenum;
typedef unsigned int GLuint;
typedef int GLint;
typedef int GLsizei;
typedef float GLfloat;
typedef char GLchar;

#define P_TEXTURE_2D 0x0DE1
#define P_TEXTURE0 0x84C0
#define P_TEXTURE_MIN_FILTER 0x2801
#define P_TEXTURE_MAG_FILTER 0x2800
#define P_TEXTURE_WRAP_S 0x2802
#define P_TEXTURE_WRAP_T 0x2803
#define P_LINEAR 0x2601
#define P_CLAMP_TO_EDGE 0x812F
#define P_RGBA 0x1908
#define P_RGBA8 0x8058
#define P_UNSIGNED_BYTE 0x1401
#define P_UNPACK_ALIGNMENT 0x0CF5
#define P_COLOR_BUFFER_BIT 0x00004000
#define P_BLEND 0x0BE2
#define P_SRC_ALPHA 0x0302
#define P_ONE_MINUS_SRC_ALPHA 0x0303
#define P_TRIANGLE_STRIP 0x0005
#define P_VERTEX_SHADER 0x8B31
#define P_FRAGMENT_SHADER 0x8B30
#define P_COMPILE_STATUS 0x8B81
#define P_LINK_STATUS 0x8B82
#define P_FRAMEBUFFER 0x8D40

typedef struct {
	void (*glViewport)(GLint, GLint, GLsizei, GLsizei);
	void (*glClearColor)(GLfloat, GLfloat, GLfloat, GLfloat);
	void (*glClear)(unsigned int);
	void (*glEnable)(GLenum);
	void (*glDisable)(GLenum);
	void (*glBlendFunc)(GLenum, GLenum);
	void (*glGenVertexArrays)(GLsizei, GLuint *);
	void (*glBindVertexArray)(GLuint);
	void (*glDeleteVertexArrays)(GLsizei, const GLuint *);
	void (*glDrawArrays)(GLenum, GLint, GLsizei);
	void (*glGenTextures)(GLsizei, GLuint *);
	void (*glDeleteTextures)(GLsizei, const GLuint *);
	void (*glActiveTexture)(GLenum);
	void (*glBindTexture)(GLenum, GLuint);
	void (*glTexParameteri)(GLenum, GLenum, GLint);
	void (*glTexImage2D)(GLenum, GLint, GLint, GLsizei, GLsizei, GLint, GLenum, GLenum, const void *);
	void (*glTexSubImage2D)(GLenum, GLint, GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, const void *);
	void (*glPixelStorei)(GLenum, GLint);
	GLuint (*glCreateShader)(GLenum);
	void (*glShaderSource)(GLuint, GLsizei, const GLchar *const *, const GLint *);
	void (*glCompileShader)(GLuint);
	void (*glGetShaderiv)(GLuint, GLenum, GLint *);
	void (*glDeleteShader)(GLuint);
	GLuint (*glCreateProgram)(void);
	void (*glAttachShader)(GLuint, GLuint);
	void (*glLinkProgram)(GLuint);
	void (*glGetProgramiv)(GLuint, GLenum, GLint *);
	void (*glDeleteProgram)(GLuint);
	void (*glUseProgram)(GLuint);
	GLint (*glGetUniformLocation)(GLuint, const GLchar *);
	void (*glUniform1i)(GLint, GLint);
	void (*glBindFramebuffer)(GLenum, GLuint);
} px_gl_t;

typedef struct {
	egfx_surface_t *surf;
	const egfx_host_api_t *host;
	px_gl_t fn;
#ifdef __APPLE__
	egfx_mtl_px_t *mtl;
#endif
	egfx_pmutex_t mu;
	GLuint vao;
	GLuint prog;
	GLuint tex;
	GLint loc_tex;
	int tex_w;
	int tex_h;
	uint8_t *rgba;
	size_t rgba_cap;
	uint8_t *gl_buf;
	size_t gl_buf_cap;
	uint8_t *io_buf;
	size_t io_buf_cap;
	int w;
	int h;
	uint64_t gen;
	uint64_t uploaded_gen;
} px_state_t;

static const char *k_px_vs =
	"#version 330 core\n"
	"out vec2 v_uv;\n"
	"void main() {\n"
	"  vec2 p = vec2((gl_VertexID & 1) != 0 ? 1.0 : -1.0,\n"
	"                (gl_VertexID & 2) != 0 ? 1.0 : -1.0);\n"
	"  v_uv = p * 0.5 + 0.5;\n"
	"  gl_Position = vec4(p, 0.0, 1.0);\n"
	"}\n";

static const char *k_px_fs =
	"#version 330 core\n"
	"in vec2 v_uv;\n"
	"out vec4 o_color;\n"
	"uniform sampler2D u_tex;\n"
	"void main() {\n"
	"  o_color = texture(u_tex, vec2(v_uv.x, 1.0 - v_uv.y));\n"
	"}\n";

static GLuint
px_build_prog (const px_gl_t *fn)
{
	GLuint vs = fn->glCreateShader(P_VERTEX_SHADER);
	GLuint fs = fn->glCreateShader(P_FRAGMENT_SHADER);
	if (!vs || !fs) {
		if (vs) fn->glDeleteShader(vs);
		if (fs) fn->glDeleteShader(fs);
		return 0;
	}
	fn->glShaderSource(vs, 1, &k_px_vs, NULL);
	fn->glCompileShader(vs);
	GLint ok = 0;
	fn->glGetShaderiv(vs, P_COMPILE_STATUS, &ok);
	if (!ok) { fn->glDeleteShader(vs); fn->glDeleteShader(fs); return 0; }
	fn->glShaderSource(fs, 1, &k_px_fs, NULL);
	fn->glCompileShader(fs);
	fn->glGetShaderiv(fs, P_COMPILE_STATUS, &ok);
	if (!ok) { fn->glDeleteShader(vs); fn->glDeleteShader(fs); return 0; }
	GLuint prog = fn->glCreateProgram();
	fn->glAttachShader(prog, vs);
	fn->glAttachShader(prog, fs);
	fn->glLinkProgram(prog);
	fn->glDeleteShader(vs);
	fn->glDeleteShader(fs);
	fn->glGetProgramiv(prog, P_LINK_STATUS, &ok);
	if (!ok) { fn->glDeleteProgram(prog); return 0; }
	return prog;
}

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
#ifdef __APPLE__
	if (gpu->api == EGFX_GPU_METAL && gpu->metal_device && gpu->metal_layer) {
		st->mtl = egfx_mtl_px_create(gpu->metal_device, gpu->metal_layer);
		if (!st->mtl) {
			egfx_pmutex_destroy(&st->mu);
			free(st);
			return NULL;
		}
		return st;
	}
#endif
	if (!gpu->gl_get_proc_address) {
		egfx_pmutex_destroy(&st->mu);
		free(st);
		return NULL;
	}
#define LD(name) \
	do { \
		*(void **) (&st->fn.name) = gpu->gl_get_proc_address(gpu->gl_proc_ctx, #name); \
		if (!st->fn.name) { egfx_pmutex_destroy(&st->mu); free(st); return NULL; } \
	} while (0)
	LD(glViewport); LD(glClearColor); LD(glClear); LD(glEnable); LD(glDisable);
	LD(glBlendFunc); LD(glGenVertexArrays); LD(glBindVertexArray);
	LD(glDeleteVertexArrays); LD(glDrawArrays); LD(glGenTextures);
	LD(glDeleteTextures); LD(glActiveTexture); LD(glBindTexture);
	LD(glTexParameteri); LD(glTexImage2D); LD(glTexSubImage2D); LD(glPixelStorei);
	LD(glCreateShader); LD(glShaderSource); LD(glCompileShader);
	LD(glGetShaderiv); LD(glDeleteShader); LD(glCreateProgram);
	LD(glAttachShader); LD(glLinkProgram); LD(glGetProgramiv);
	LD(glDeleteProgram); LD(glUseProgram); LD(glGetUniformLocation);
	LD(glUniform1i); LD(glBindFramebuffer);
#undef LD
	st->fn.glGenVertexArrays(1, &st->vao);
	st->prog = px_build_prog(&st->fn);
	if (!st->vao || !st->prog) {
		if (st->prog) st->fn.glDeleteProgram(st->prog);
		if (st->vao) st->fn.glDeleteVertexArrays(1, &st->vao);
		egfx_pmutex_destroy(&st->mu);
		free(st);
		return NULL;
	}
	st->loc_tex = st->fn.glGetUniformLocation(st->prog, "u_tex");
	return st;
}

static bool
px_needs_redraw (void *user)
{
	px_state_t *st = (px_state_t *) user;
	if (!st) return false;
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
		/* Swap staging pointers under lock so the GPU thread uploads with zero
		   malloc/free and zero extra full-frame memcpy. */
		uint8_t *tmp_ptr = st->gl_buf;
		size_t tmp_cap = st->gl_buf_cap;
		st->gl_buf = st->rgba;
		st->gl_buf_cap = st->rgba_cap;
		st->rgba = tmp_ptr;
		st->rgba_cap = tmp_cap;
		pw = st->w; ph = st->h; g = st->gen;
		need_upload = true;
	}
	egfx_pmutex_unlock(&st->mu);

	if (!need_upload || !st->gl_buf)
		return;
#ifdef __APPLE__
	if (st->mtl) {
		egfx_mtl_px_upload(st->mtl, st->gl_buf, pw, ph);
		egfx_pmutex_lock(&st->mu);
		st->uploaded_gen = g;
		egfx_pmutex_unlock(&st->mu);
		return;
	}
#endif
	if (!st->tex) {
		st->fn.glGenTextures(1, &st->tex);
		st->fn.glBindTexture(P_TEXTURE_2D, st->tex);
		st->fn.glTexParameteri(P_TEXTURE_2D, P_TEXTURE_MIN_FILTER, P_LINEAR);
		st->fn.glTexParameteri(P_TEXTURE_2D, P_TEXTURE_MAG_FILTER, P_LINEAR);
		st->fn.glTexParameteri(P_TEXTURE_2D, P_TEXTURE_WRAP_S, P_CLAMP_TO_EDGE);
		st->fn.glTexParameteri(P_TEXTURE_2D, P_TEXTURE_WRAP_T, P_CLAMP_TO_EDGE);
	} else {
		st->fn.glBindTexture(P_TEXTURE_2D, st->tex);
	}
	st->fn.glPixelStorei(P_UNPACK_ALIGNMENT, 1);
	if (st->tex_w == pw && st->tex_h == ph) {
		st->fn.glTexSubImage2D(P_TEXTURE_2D, 0, 0, 0, pw, ph,
		                       P_RGBA, P_UNSIGNED_BYTE, st->gl_buf);
	} else {
		st->fn.glTexImage2D(P_TEXTURE_2D, 0, P_RGBA8, pw, ph, 0,
		                    P_RGBA, P_UNSIGNED_BYTE, st->gl_buf);
		st->tex_w = pw;
		st->tex_h = ph;
	}
	egfx_pmutex_lock(&st->mu);
	st->uploaded_gen = g;
	egfx_pmutex_unlock(&st->mu);
}

static bool
px_render (void *user, int fbo, int phys_w, int phys_h, bool visible)
{
	px_state_t *st = (px_state_t *) user;
	if (!st || !visible || phys_w <= 0 || phys_h <= 0)
		return false;
	px_sync_upload(st);

	egfx_surface_state_t ss;
	st->host->get_surface_state(st->surf, &ss);
	float clear_rgba[4] = {
		ss.bg_rgba[0], ss.bg_rgba[1], ss.bg_rgba[2],
		ss.transparent ? 0.0f : ss.bg_rgba[3]
	};
#ifdef __APPLE__
	if (st->mtl)
		return egfx_mtl_px_render(st->mtl, phys_w, phys_h, clear_rgba);
#endif
	st->fn.glBindFramebuffer(P_FRAMEBUFFER, (GLuint) fbo);
	st->fn.glViewport(0, 0, phys_w, phys_h);
	st->fn.glClearColor(clear_rgba[0], clear_rgba[1], clear_rgba[2], clear_rgba[3]);
	st->fn.glClear(P_COLOR_BUFFER_BIT);

	if (st->tex) {
		st->fn.glUseProgram(st->prog);
		st->fn.glActiveTexture(P_TEXTURE0);
		st->fn.glBindTexture(P_TEXTURE_2D, st->tex);
		if (st->loc_tex >= 0) st->fn.glUniform1i(st->loc_tex, 0);
		st->fn.glEnable(P_BLEND);
		st->fn.glBlendFunc(P_SRC_ALPHA, P_ONE_MINUS_SRC_ALPHA);
		st->fn.glBindVertexArray(st->vao);
		st->fn.glDrawArrays(P_TRIANGLE_STRIP, 0, 4);
		st->fn.glDisable(P_BLEND);
	}
	return true;
}

static bool
px_grab_rgba (void *user, int w, int h, uint8_t *dst_rgba)
{
	px_state_t *st = (px_state_t *) user;
	if (!st || !dst_rgba || w <= 0 || h <= 0)
		return false;
#ifdef __APPLE__
	if (st->mtl) {
		px_sync_upload(st);
		egfx_surface_state_t ss;
		st->host->get_surface_state(st->surf, &ss);
		float clear_rgba[4] = {
			ss.bg_rgba[0], ss.bg_rgba[1], ss.bg_rgba[2],
			ss.transparent ? 0.0f : ss.bg_rgba[3]
		};
		return egfx_mtl_px_grab(st->mtl, w, h, clear_rgba, dst_rgba);
	}
#endif
	return false;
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
					dst[x * 4 + 0] = g; dst[x * 4 + 1] = g;
					dst[x * 4 + 2] = g; dst[x * 4 + 3] = 255;
				}
			}
		}
	}
	st->w = w; st->h = h;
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
			/* Zero-memcpy pointer swap into staging buffer under lock. */
			egfx_pmutex_lock(&st->mu);
			uint8_t *tmp_ptr = st->rgba;
			size_t tmp_cap = st->rgba_cap;
			st->rgba = st->io_buf;
			st->rgba_cap = st->io_buf_cap;
			st->io_buf = tmp_ptr;
			st->io_buf_cap = tmp_cap;
			st->w = w; st->h = h;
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
	if (!st) return;
#ifdef __APPLE__
	if (st->mtl) {
		egfx_mtl_px_destroy(st->mtl);
		st->mtl = NULL;
	} else
#endif
	{
		if (st->tex) st->fn.glDeleteTextures(1, &st->tex);
		if (st->prog) st->fn.glDeleteProgram(st->prog);
		if (st->vao) st->fn.glDeleteVertexArrays(1, &st->vao);
	}
	free(st->rgba);
	free(st->gl_buf);
	free(st->io_buf);
	egfx_pmutex_destroy(&st->mu);
	free(st);
}

const egfx_provider_vtable_t egfx_provider_pixels_vtable = {
	.abi_version  = EGFX_ABI_VERSION,
	.name         = "pixels",
	.create       = px_create,
	.render       = px_render,
	.needs_redraw = px_needs_redraw,
	.call         = px_call,
	.grab_rgba    = px_grab_rgba,
	.destroy      = px_destroy,
};
