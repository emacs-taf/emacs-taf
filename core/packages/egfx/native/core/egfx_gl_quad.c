/* egfx_gl_quad.c --- Minimal L0 OpenGL presentation & FBO snapshot helper  -*- c-file-style: "linux" -*-

   Strictly L0 host infrastructure: dispatches rendering to the surface's
   `egfx_provider_vtable_t', provides offscreen FBO readback (`grab_rgba'),
   optional `host->upload_pixels' quad blitting, and zero-disk RGBA->TIFF
   encoding.  Zero knowledge of shaders, 2D vectors, fonts, or SHM.

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#include "egfx_internal.h"

#include <stdlib.h>
#include <string.h>

typedef unsigned int GLenum;
typedef unsigned int GLuint;
typedef int GLint;
typedef int GLsizei;
typedef float GLfloat;
typedef char GLchar;

#define Q_TEXTURE_2D         0x0DE1
#define Q_TEXTURE0           0x84C0
#define Q_TEXTURE_MIN_FILTER 0x2801
#define Q_TEXTURE_MAG_FILTER 0x2800
#define Q_TEXTURE_WRAP_S     0x2802
#define Q_TEXTURE_WRAP_T     0x2803
#define Q_LINEAR             0x2601
#define Q_CLAMP_TO_EDGE      0x812F
#define Q_RGBA               0x1908
#define Q_RGBA8              0x8058
#define Q_UNSIGNED_BYTE      0x1401
#define Q_UNPACK_ALIGNMENT   0x0CF5
#define Q_PACK_ALIGNMENT     0x0D05
#define Q_COLOR_BUFFER_BIT   0x00004000
#define Q_BLEND              0x0BE2
#define Q_SRC_ALPHA          0x0302
#define Q_ONE_MINUS_SRC_ALPHA 0x0303
#define Q_TRIANGLE_STRIP     0x0005
#define Q_VERTEX_SHADER      0x8B31
#define Q_FRAGMENT_SHADER    0x8B30
#define Q_COMPILE_STATUS     0x8B81
#define Q_LINK_STATUS        0x8B82
#define Q_FRAMEBUFFER        0x8D40
#define Q_COLOR_ATTACHMENT0  0x8CE0
#define Q_FRAMEBUFFER_COMPLETE 0x8CD5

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
	void (*glPixelStorei)(GLenum, GLint);
	void (*glReadPixels)(GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *);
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
	void (*glGenFramebuffers)(GLsizei, GLuint *);
	void (*glDeleteFramebuffers)(GLsizei, const GLuint *);
	void (*glBindFramebuffer)(GLenum, GLuint);
	void (*glFramebufferTexture2D)(GLenum, GLenum, GLenum, GLuint, GLint);
	GLenum (*glCheckFramebufferStatus)(GLenum);
	void (*glFinish)(void);
} quad_procs_t;

struct egfx_gl_quad {
	quad_procs_t fn;
	bool ready;
	GLuint vao;
	GLuint prog;
	GLuint staged_tex;
	uint64_t staged_uploaded_gen;
	GLuint grab_fbo;
	GLuint grab_tex;
	int grab_w;
	int grab_h;
};

static const char *k_quad_vs =
	"#version 330 core\n"
	"out vec2 v_uv;\n"
	"void main() {\n"
	"  vec2 p = vec2((gl_VertexID & 1) != 0 ? 1.0 : -1.0,\n"
	"                (gl_VertexID & 2) != 0 ? 1.0 : -1.0);\n"
	"  v_uv = p * 0.5 + 0.5;\n"
	"  gl_Position = vec4(p, 0.0, 1.0);\n"
	"}\n";

static const char *k_quad_fs =
	"#version 330 core\n"
	"in vec2 v_uv;\n"
	"out vec4 o_color;\n"
	"uniform sampler2D u_tex;\n"
	"void main() {\n"
	"  o_color = texture(u_tex, vec2(v_uv.x, 1.0 - v_uv.y));\n"
	"}\n";

static GLuint
quad_compile_prog (const quad_procs_t *fn)
{
	GLuint vs = fn->glCreateShader(Q_VERTEX_SHADER);
	GLuint fs = fn->glCreateShader(Q_FRAGMENT_SHADER);
	if (!vs || !fs) {
		if (vs) fn->glDeleteShader(vs);
		if (fs) fn->glDeleteShader(fs);
		return 0;
	}
	fn->glShaderSource(vs, 1, &k_quad_vs, NULL);
	fn->glCompileShader(vs);
	GLint ok = 0;
	fn->glGetShaderiv(vs, Q_COMPILE_STATUS, &ok);
	if (!ok) { fn->glDeleteShader(vs); fn->glDeleteShader(fs); return 0; }

	fn->glShaderSource(fs, 1, &k_quad_fs, NULL);
	fn->glCompileShader(fs);
	fn->glGetShaderiv(fs, Q_COMPILE_STATUS, &ok);
	if (!ok) { fn->glDeleteShader(vs); fn->glDeleteShader(fs); return 0; }

	GLuint prog = fn->glCreateProgram();
	fn->glAttachShader(prog, vs);
	fn->glAttachShader(prog, fs);
	fn->glLinkProgram(prog);
	fn->glDeleteShader(vs);
	fn->glDeleteShader(fs);
	fn->glGetProgramiv(prog, Q_LINK_STATUS, &ok);
	if (!ok) { fn->glDeleteProgram(prog); return 0; }
	return prog;
}

egfx_gl_quad_t *
egfx_quad_create (const egfx_gpu_desc_t *gpu)
{
	egfx_gl_quad_t *q = calloc(1, sizeof *q);
	if (!q || !gpu || !gpu->gl_get_proc_address)
		return q;
#define QLOAD(name) \
	do { \
		*(void **) (&q->fn.name) = gpu->gl_get_proc_address(gpu->gl_proc_ctx, #name); \
		if (!q->fn.name) return q; \
	} while (0)
	QLOAD(glViewport); QLOAD(glClearColor); QLOAD(glClear);
	QLOAD(glEnable); QLOAD(glDisable); QLOAD(glBlendFunc);
	QLOAD(glGenVertexArrays); QLOAD(glBindVertexArray); QLOAD(glDeleteVertexArrays);
	QLOAD(glDrawArrays); QLOAD(glGenTextures); QLOAD(glDeleteTextures);
	QLOAD(glActiveTexture); QLOAD(glBindTexture); QLOAD(glTexParameteri);
	QLOAD(glTexImage2D); QLOAD(glPixelStorei); QLOAD(glReadPixels);
	QLOAD(glCreateShader); QLOAD(glShaderSource); QLOAD(glCompileShader);
	QLOAD(glGetShaderiv); QLOAD(glDeleteShader); QLOAD(glCreateProgram);
	QLOAD(glAttachShader); QLOAD(glLinkProgram); QLOAD(glGetProgramiv);
	QLOAD(glDeleteProgram); QLOAD(glUseProgram); QLOAD(glGetUniformLocation);
	QLOAD(glUniform1i); QLOAD(glGenFramebuffers); QLOAD(glDeleteFramebuffers);
	QLOAD(glBindFramebuffer); QLOAD(glFramebufferTexture2D);
	QLOAD(glCheckFramebufferStatus); QLOAD(glFinish);
#undef QLOAD

	q->fn.glGenVertexArrays(1, &q->vao);
	q->prog = quad_compile_prog(&q->fn);
	q->ready = (q->vao != 0 && q->prog != 0);
	return q;
}

bool
egfx_quad_is_ready (const egfx_gl_quad_t *q)
{
	return q && q->ready;
}

void
egfx_quad_destroy (egfx_gl_quad_t *q)
{
	if (!q)
		return;
	if (q->ready) {
		if (q->staged_tex) q->fn.glDeleteTextures(1, &q->staged_tex);
		if (q->grab_tex)   q->fn.glDeleteTextures(1, &q->grab_tex);
		if (q->grab_fbo)   q->fn.glDeleteFramebuffers(1, &q->grab_fbo);
		if (q->prog)       q->fn.glDeleteProgram(q->prog);
		if (q->vao)        q->fn.glDeleteVertexArrays(1, &q->vao);
	}
	free(q);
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

static bool
egfx_quad_render_staged (egfx_surface_t *s, int fbo, int phys_w, int phys_h)
{
	egfx_gl_quad_t *q = s->quad;
	if (!q || !q->ready)
		return false;
	uint8_t *copy = NULL;
	int pw = 0, ph = 0;
	uint64_t gen = 0;
	egfx_mutex_lock(&s->mu);
	if (s->staged_rgba && s->staged_w > 0 && s->staged_h > 0
	    && s->staged_gen != q->staged_uploaded_gen) {
		size_t nb = (size_t) s->staged_w * (size_t) s->staged_h * 4;
		copy = malloc(nb);
		if (copy) {
			memcpy(copy, s->staged_rgba, nb);
			pw = s->staged_w;
			ph = s->staged_h;
			gen = s->staged_gen;
		}
	}
	float bg[4] = { s->cfg.bg_rgba[0], s->cfg.bg_rgba[1],
	                s->cfg.bg_rgba[2], s->cfg.transparent ? 0.0f : s->cfg.bg_rgba[3] };
	egfx_mutex_unlock(&s->mu);

	if (copy) {
		if (!q->staged_tex) q->fn.glGenTextures(1, &q->staged_tex);
		q->fn.glBindTexture(Q_TEXTURE_2D, q->staged_tex);
		q->fn.glTexParameteri(Q_TEXTURE_2D, Q_TEXTURE_MIN_FILTER, Q_LINEAR);
		q->fn.glTexParameteri(Q_TEXTURE_2D, Q_TEXTURE_MAG_FILTER, Q_LINEAR);
		q->fn.glTexParameteri(Q_TEXTURE_2D, Q_TEXTURE_WRAP_S, Q_CLAMP_TO_EDGE);
		q->fn.glTexParameteri(Q_TEXTURE_2D, Q_TEXTURE_WRAP_T, Q_CLAMP_TO_EDGE);
		q->fn.glPixelStorei(Q_UNPACK_ALIGNMENT, 1);
		q->fn.glTexImage2D(Q_TEXTURE_2D, 0, Q_RGBA8, pw, ph, 0, Q_RGBA, Q_UNSIGNED_BYTE, copy);
		q->staged_uploaded_gen = gen;
		free(copy);
	}
	q->fn.glBindFramebuffer(Q_FRAMEBUFFER, (GLuint) fbo);
	q->fn.glViewport(0, 0, phys_w, phys_h);
	q->fn.glClearColor(bg[0], bg[1], bg[2], bg[3]);
	q->fn.glClear(Q_COLOR_BUFFER_BIT);
	if (q->staged_tex) {
		q->fn.glUseProgram(q->prog);
		q->fn.glActiveTexture(Q_TEXTURE0);
		q->fn.glBindTexture(Q_TEXTURE_2D, q->staged_tex);
		GLint loc = q->fn.glGetUniformLocation(q->prog, "u_tex");
		if (loc >= 0) q->fn.glUniform1i(loc, 0);
		q->fn.glEnable(Q_BLEND);
		q->fn.glBlendFunc(Q_SRC_ALPHA, Q_ONE_MINUS_SRC_ALPHA);
		q->fn.glBindVertexArray(q->vao);
		q->fn.glDrawArrays(Q_TRIANGLE_STRIP, 0, 4);
		q->fn.glDisable(Q_BLEND);
	}
	return true;
}

bool
egfx_core_render_surface (egfx_surface_t *s, int fbo, int phys_w, int phys_h)
{
	if (!s || phys_w <= 0 || phys_h <= 0)
		return false;
	if (s->vtable && s->vtable->render && s->provider_user)
		return s->vtable->render(s->provider_user, fbo, phys_w, phys_h, true);
	return egfx_quad_render_staged(s, fbo, phys_w, phys_h);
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
	egfx_gl_quad_t *q = s->quad;
	if (!q || !q->ready)
		return false;
	if (!q->grab_fbo) q->fn.glGenFramebuffers(1, &q->grab_fbo);
	if (!q->grab_tex) q->fn.glGenTextures(1, &q->grab_tex);
	if (q->grab_w != w || q->grab_h != h) {
		q->fn.glBindTexture(Q_TEXTURE_2D, q->grab_tex);
		q->fn.glTexParameteri(Q_TEXTURE_2D, Q_TEXTURE_MIN_FILTER, Q_LINEAR);
		q->fn.glTexParameteri(Q_TEXTURE_2D, Q_TEXTURE_MAG_FILTER, Q_LINEAR);
		q->fn.glTexImage2D(Q_TEXTURE_2D, 0, Q_RGBA8, w, h, 0, Q_RGBA, Q_UNSIGNED_BYTE, NULL);
		q->grab_w = w;
		q->grab_h = h;
	}
	q->fn.glBindFramebuffer(Q_FRAMEBUFFER, q->grab_fbo);
	q->fn.glFramebufferTexture2D(Q_FRAMEBUFFER, Q_COLOR_ATTACHMENT0, Q_TEXTURE_2D, q->grab_tex, 0);
	if (q->fn.glCheckFramebufferStatus(Q_FRAMEBUFFER) != Q_FRAMEBUFFER_COMPLETE) {
		q->fn.glBindFramebuffer(Q_FRAMEBUFFER, 0);
		return false;
	}
	bool ok = egfx_core_render_surface(s, (int) q->grab_fbo, w, h);
	if (ok) {
		q->fn.glBindFramebuffer(Q_FRAMEBUFFER, q->grab_fbo);
		q->fn.glPixelStorei(Q_PACK_ALIGNMENT, 1);
		q->fn.glFinish();
		uint8_t *tmp = malloc((size_t) w * (size_t) h * 4);
		if (!tmp) {
			ok = false;
		} else {
			q->fn.glReadPixels(0, 0, w, h, Q_RGBA, Q_UNSIGNED_BYTE, tmp);
			size_t row = (size_t) w * 4;
			for (int y = 0; y < h; y++)
				memcpy(dst_rgba + (size_t) y * row,
				       tmp + (size_t) (h - 1 - y) * row, row);
			free(tmp);
		}
	}
	q->fn.glBindFramebuffer(Q_FRAMEBUFFER, 0);
	return ok;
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
