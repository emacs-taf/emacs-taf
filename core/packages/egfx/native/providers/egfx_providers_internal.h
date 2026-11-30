/* egfx_providers_internal.h --- Private header shared ONLY inside native/providers/
   Strictly includes only `egfx_abi.h' (never `core/egfx_internal.h' or `emacs-module.h').
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef EGFX_PROVIDERS_INTERNAL_H
#define EGFX_PROVIDERS_INTERNAL_H

#include "egfx_abi.h"

#ifdef _WIN32
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <windows.h>
typedef CRITICAL_SECTION egfx_pmutex_t;
static inline void egfx_pmutex_init (egfx_pmutex_t *m)    { InitializeCriticalSection(m); }
static inline void egfx_pmutex_destroy (egfx_pmutex_t *m) { DeleteCriticalSection(m); }
static inline void egfx_pmutex_lock (egfx_pmutex_t *m)    { EnterCriticalSection(m); }
static inline void egfx_pmutex_unlock (egfx_pmutex_t *m)  { LeaveCriticalSection(m); }
#else
#  include <pthread.h>
typedef pthread_mutex_t egfx_pmutex_t;
static inline void egfx_pmutex_init (egfx_pmutex_t *m)    { pthread_mutex_init(m, NULL); }
static inline void egfx_pmutex_destroy (egfx_pmutex_t *m) { pthread_mutex_destroy(m); }
static inline void egfx_pmutex_lock (egfx_pmutex_t *m)    { pthread_mutex_lock(m); }
static inline void egfx_pmutex_unlock (egfx_pmutex_t *m)  { pthread_mutex_unlock(m); }
#endif

#define EGFX_TEXT_BOLD      (1u << 0)
#define EGFX_TEXT_ITALIC    (1u << 1)
#define EGFX_TEXT_UNDERLINE (1u << 2)
#define EGFX_TEXT_STRIKE    (1u << 3)
#define EGFX_TEXT_SEMIBOLD  (1u << 4)

extern const egfx_provider_vtable_t egfx_provider_pixels_vtable;
extern const egfx_provider_vtable_t egfx_provider_2d_vtable;

/* Optional hook exposed by core so providers can register a platform text measurer
   without core depending on providers headers. */
typedef bool (*egfx_text_measure_fn)(const char *utf8, float size_px,
                                     const char *family, uint32_t flags,
                                     float *out_w, float *out_h,
                                     float *out_ascent, float *out_descent);
extern void egfx_core_set_text_measurer (egfx_text_measure_fn fn);

/* Platform native text measurer (CoreText on macOS, stub on others). */
bool egfx_text_measure (const char *utf8, float size_px, const char *family,
                        uint32_t flags, float *out_w, float *out_h,
                        float *out_ascent, float *out_descent);

/* Platform native text rasterizer (CoreText on macOS, fallback on others).
   Sets `*out_is_color = true' when full RGBA color glyphs (such as Apple Color
   Emoji) are present; otherwise emits white RGB + coverage alpha for GPU tinting.
   Caller frees `*out_rgba'. */
bool egfx_text_rasterize_ex (const char *utf8, float size_px, const char *family,
                             uint32_t flags, uint8_t **out_rgba,
                             int *out_w, int *out_h, bool *out_is_color);

/* Platform native image file decoder (ImageIO/CoreGraphics on macOS).
   Decodes PNG/JPEG/GIF/WebP/TIFF into straight top-down RGBA8 bytes.
   Caller frees `*out_rgba'. */
bool egfx_image_load_file (const char *path,
                           uint8_t **out_rgba, int *out_w, int *out_h);

#endif /* EGFX_PROVIDERS_INTERNAL_H */
