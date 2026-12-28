/* egfx_abi.h --- Stable versioned C Provider ABI (v3) for egfx  -*- c-file-style: "linux" -*-

   Zero OS GUI header dependencies and zero `emacs-module.h' dependencies.
   Both built-in L1 providers (`pixels', `egfx-2d') and external dynamic
   modules (`libmpv', `libretro', `PDFium', `Skia/Vello', etc.) include only
   this header, obtain `const egfx_host_api_t *' from Emacs via
   `(egfx-abi-handle)', and register an `egfx_provider_vtable_t' with zero
   cross-library linking.

   Modern native GPU backends across all platforms (zero OpenGL):
     - macOS:   Metal (`CAMetalLayer`)
     - Windows: Direct3D 11 (`DXGI` Flip Model + `DirectComposition`)
     - Linux:   Vulkan 1.0+ (`X11` / `Wayland` WSI)

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#ifndef EGFX_ABI_H
#define EGFX_ABI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define EGFX_ABI_VERSION 3u

typedef enum {
	EGFX_PLATFORM_UNKNOWN = 0,
	EGFX_PLATFORM_MACOS   = 1,
	EGFX_PLATFORM_X11     = 2,
	EGFX_PLATFORM_WAYLAND = 3,
	EGFX_PLATFORM_WIN32   = 4,
	EGFX_PLATFORM_GTK     = 5
} egfx_platform_t;

typedef enum {
	EGFX_GPU_NONE   = 0,
	EGFX_GPU_METAL  = 1,
	EGFX_GPU_D3D11  = 2,
	EGFX_GPU_VULKAN = 3
} egfx_gpu_api_t;

typedef enum {
	EGFX_PIXEL_RGBA8 = 1,
	EGFX_PIXEL_BGRA8 = 2,
	EGFX_PIXEL_RGB24 = 3,
	EGFX_PIXEL_GRAY8 = 4
} egfx_pixel_format_t;

/* Decoupled pointer and keyboard routing policies. */
typedef enum {
	EGFX_POINTER_PASS_THROUGH = 0,
	EGFX_POINTER_HOVER        = 1,
	EGFX_POINTER_CAPTURE      = 2,
	EGFX_POINTER_LOCK         = 3 /* Hidden cursor + relative (dx, dy) for 3D/FPS */
} egfx_pointer_mode_t;

typedef enum {
	EGFX_KEYBOARD_EMACS = 0, /* Keyboard always stays in Emacs keymap */
	EGFX_KEYBOARD_RAW   = 1, /* Raw physical key-down/key-up for games */
	EGFX_KEYBOARD_IME   = 2  /* Native OS IME (NSTextInputClient) + terminal keys */
} egfx_keyboard_mode_t;

typedef enum {
	EGFX_PACING_ON_DEMAND = 0,
	EGFX_PACING_VSYNC     = 1,
	EGFX_PACING_MANUAL    = 2
} egfx_pacing_t;

typedef enum {
	EGFX_FIT_FILL    = 0, /* Stretch to fill surface (default) */
	EGFX_FIT_CONTAIN = 1, /* Preserve aspect ratio with background bars */
	EGFX_FIT_INTEGER = 2  /* Largest integer scale centered, fallback contain */
} egfx_fit_mode_t;

typedef enum {
	EGFX_FILTER_LINEAR  = 0, /* Smooth bilinear (default) */
	EGFX_FILTER_NEAREST = 1  /* Crisp nearest-neighbor for pixel art */
} egfx_filter_mode_t;

typedef enum {
	EGFX_EV_POINTER_MOVE         = 1,
	EGFX_EV_POINTER_DOWN         = 2,
	EGFX_EV_POINTER_UP           = 3,
	EGFX_EV_WHEEL                = 4,
	EGFX_EV_PINCH                = 5,
	EGFX_EV_KEY_DOWN             = 6,
	EGFX_EV_KEY_UP               = 7,
	EGFX_EV_POINTER_LEAVE        = 8,
	EGFX_EV_FOCUS_IN             = 9,
	EGFX_EV_FOCUS_OUT            = 10,
	EGFX_EV_GAMEPAD_CONNECTED    = 11,
	EGFX_EV_GAMEPAD_DISCONNECTED = 12,
	EGFX_EV_GAMEPAD_BUTTON_DOWN  = 13,
	EGFX_EV_GAMEPAD_BUTTON_UP    = 14,
	EGFX_EV_GAMEPAD_AXIS         = 15,
	EGFX_EV_TEXT_INPUT           = 16,
	EGFX_EV_IME_PREEDIT          = 17
} egfx_event_type_t;

/* Canonical cross-platform gamepad buttons (Standard Gamepad / SDL layout).
   Delivered in `egfx_input_event_t.code' with `clicks = pad_id (0..3)'. */
typedef enum {
	EGFX_GP_BTN_SOUTH      = 0,  /* Xbox A / PS Cross / Nintendo B */
	EGFX_GP_BTN_EAST       = 1,  /* Xbox B / PS Circle / Nintendo A */
	EGFX_GP_BTN_WEST       = 2,  /* Xbox X / PS Square / Nintendo Y */
	EGFX_GP_BTN_NORTH      = 3,  /* Xbox Y / PS Triangle / Nintendo X */
	EGFX_GP_BTN_L1         = 4,  /* Left Shoulder */
	EGFX_GP_BTN_R1         = 5,  /* Right Shoulder */
	EGFX_GP_BTN_L2         = 6,  /* Left Trigger (digital) */
	EGFX_GP_BTN_R2         = 7,  /* Right Trigger (digital) */
	EGFX_GP_BTN_SELECT     = 8,  /* Back / Share / Minus */
	EGFX_GP_BTN_START      = 9,  /* Start / Options / Plus */
	EGFX_GP_BTN_L3         = 10, /* Left Stick press */
	EGFX_GP_BTN_R3         = 11, /* Right Stick press */
	EGFX_GP_BTN_DPAD_UP    = 12,
	EGFX_GP_BTN_DPAD_DOWN  = 13,
	EGFX_GP_BTN_DPAD_LEFT  = 14,
	EGFX_GP_BTN_DPAD_RIGHT = 15,
	EGFX_GP_BTN_HOME       = 16, /* Guide / PS / Home */
	EGFX_GP_BTN_COUNT      = 17
} egfx_gamepad_button_t;

/* Canonical cross-platform gamepad axes.
   Delivered in `egfx_input_event_t.code' with `clicks = pad_id (0..3)' and
   normalized value in `egfx_input_event_t.x' (sticks -1..+1, triggers 0..+1). */
typedef enum {
	EGFX_GP_AXIS_LEFT_X  = 0, /* -1.0 (left) .. +1.0 (right) */
	EGFX_GP_AXIS_LEFT_Y  = 1, /* -1.0 (up)   .. +1.0 (down) */
	EGFX_GP_AXIS_RIGHT_X = 2, /* -1.0 (left) .. +1.0 (right) */
	EGFX_GP_AXIS_RIGHT_Y = 3, /* -1.0 (up)   .. +1.0 (down) */
	EGFX_GP_AXIS_L2      = 4, /*  0.0        .. +1.0 */
	EGFX_GP_AXIS_R2      = 5, /*  0.0        .. +1.0 */
	EGFX_GP_AXIS_COUNT   = 6
} egfx_gamepad_axis_t;

/* Canonical cross-platform physical key codes (USB HID Usage Page 0x07).
   Delivered in `egfx_input_event_t.code' for KEY_DOWN and KEY_UP on all OSes. */
typedef enum {
	EGFX_KEY_UNKNOWN    = 0,
	EGFX_KEY_A          = 4,
	EGFX_KEY_B          = 5,
	EGFX_KEY_C          = 6,
	EGFX_KEY_D          = 7,
	EGFX_KEY_E          = 8,
	EGFX_KEY_F          = 9,
	EGFX_KEY_G          = 10,
	EGFX_KEY_H          = 11,
	EGFX_KEY_I          = 12,
	EGFX_KEY_J          = 13,
	EGFX_KEY_K          = 14,
	EGFX_KEY_L          = 15,
	EGFX_KEY_M          = 16,
	EGFX_KEY_N          = 17,
	EGFX_KEY_O          = 18,
	EGFX_KEY_P          = 19,
	EGFX_KEY_Q          = 20,
	EGFX_KEY_R          = 21,
	EGFX_KEY_S          = 22,
	EGFX_KEY_T          = 23,
	EGFX_KEY_U          = 24,
	EGFX_KEY_V          = 25,
	EGFX_KEY_W          = 26,
	EGFX_KEY_X          = 27,
	EGFX_KEY_Y          = 28,
	EGFX_KEY_Z          = 29,
	EGFX_KEY_1          = 30,
	EGFX_KEY_2          = 31,
	EGFX_KEY_3          = 32,
	EGFX_KEY_4          = 33,
	EGFX_KEY_5          = 34,
	EGFX_KEY_6          = 35,
	EGFX_KEY_7          = 36,
	EGFX_KEY_8          = 37,
	EGFX_KEY_9          = 38,
	EGFX_KEY_0          = 39,
	EGFX_KEY_ENTER      = 40,
	EGFX_KEY_ESCAPE     = 41,
	EGFX_KEY_BACKSPACE  = 42,
	EGFX_KEY_TAB        = 43,
	EGFX_KEY_SPACE      = 44,
	EGFX_KEY_MINUS      = 45,
	EGFX_KEY_EQUAL      = 46,
	EGFX_KEY_LBRACKET   = 47,
	EGFX_KEY_RBRACKET   = 48,
	EGFX_KEY_BACKSLASH  = 49,
	EGFX_KEY_SEMICOLON  = 51,
	EGFX_KEY_APOSTROPHE = 52,
	EGFX_KEY_GRAVE      = 53,
	EGFX_KEY_COMMA      = 54,
	EGFX_KEY_PERIOD     = 55,
	EGFX_KEY_SLASH      = 56,
	EGFX_KEY_F1         = 58,
	EGFX_KEY_F2         = 59,
	EGFX_KEY_F3         = 60,
	EGFX_KEY_F4         = 61,
	EGFX_KEY_F5         = 62,
	EGFX_KEY_F6         = 63,
	EGFX_KEY_F7         = 64,
	EGFX_KEY_F8         = 65,
	EGFX_KEY_F9         = 66,
	EGFX_KEY_F10        = 67,
	EGFX_KEY_F11        = 68,
	EGFX_KEY_F12        = 69,
	EGFX_KEY_INSERT     = 73,
	EGFX_KEY_HOME       = 74,
	EGFX_KEY_PAGEUP     = 75,
	EGFX_KEY_DELETE     = 76,
	EGFX_KEY_END        = 77,
	EGFX_KEY_PAGEDOWN   = 78,
	EGFX_KEY_RIGHT      = 79,
	EGFX_KEY_LEFT       = 80,
	EGFX_KEY_DOWN       = 81,
	EGFX_KEY_UP         = 82,
	EGFX_KEY_LCTRL      = 224,
	EGFX_KEY_LSHIFT     = 225,
	EGFX_KEY_LALT       = 226,
	EGFX_KEY_LSUPER     = 227,
	EGFX_KEY_RCTRL      = 228,
	EGFX_KEY_RSHIFT     = 229,
	EGFX_KEY_RALT       = 230,
	EGFX_KEY_RSUPER     = 231
} egfx_key_t;

typedef enum {
	EGFX_PHASE_NONE    = 0,
	EGFX_PHASE_BEGIN   = 1,
	EGFX_PHASE_CHANGED = 2,
	EGFX_PHASE_END     = 3
} egfx_event_phase_t;

#define EGFX_MOD_SHIFT (1u << 0)
#define EGFX_MOD_CTRL  (1u << 1)
#define EGFX_MOD_ALT   (1u << 2)
#define EGFX_MOD_SUPER (1u << 3)

/* Raw native window handles compatible with Rust `raw-window-handle'. */
typedef struct {
	egfx_platform_t platform;
	union {
		struct { void *ns_view; void *ca_layer; } macos;
		struct { void *display; unsigned long window; } x11;
		struct { void *wl_display; void *wl_surface; } wayland;
		struct { void *hwnd; void *hinstance; } win32;
		struct { void *gtk_widget; void *gtk_window; } gtk;
	} handle;
} egfx_raw_window_handle_t;

/* Native modern GPU device and presentation target descriptor. */
typedef struct {
	egfx_gpu_api_t api;
	/* macOS Metal */
	void *metal_device;
	void *metal_layer;
	/* Windows Direct3D 11 + DXGI / DirectComposition */
	void *d3d11_device;
	void *d3d11_context;
	void *dxgi_swapchain;
	bool  d3d11_composition;
	/* Linux Vulkan (X11 / Wayland WSI) */
	void *vk_instance;
	void *vk_physical_device;
	void *vk_device;
	void *vk_queue;
	uint32_t vk_queue_family;
	uint64_t vk_surface;
	void *(*vk_get_instance_proc_addr)(void *instance, const char *name);
	void *(*vk_get_device_proc_addr)(void *device, const char *name);
} egfx_gpu_desc_t;

typedef struct {
	egfx_event_type_t type;
	double x;
	double y;
	double dx;
	double dy;
	uint32_t code;       /* mouse button (1=L,2=M,3=R) or physical key scancode */
	uint32_t modifiers;  /* EGFX_MOD_* bitmask */
	uint32_t phase;      /* egfx_event_phase_t */
	uint32_t clicks;     /* click count or key repeat flag */
	char key_utf8[16];   /* optional printable key label */
} egfx_input_event_t;

/* Universal typed value for Elisp <-> C Provider `call' and `emit_event'.
   Providers returning heap-allocated data set `owned = true' so the core
   frees `ptr' via `free()' immediately after converting to Emacs Lisp. */
typedef enum {
	EGFX_VAL_NIL = 0,
	EGFX_VAL_BOOL,
	EGFX_VAL_INT,
	EGFX_VAL_DOUBLE,
	EGFX_VAL_STRING,
	EGFX_VAL_SYMBOL,
	EGFX_VAL_FLOAT_ARRAY,
	EGFX_VAL_BYTES
} egfx_val_kind_t;

typedef struct {
	egfx_val_kind_t kind;
	bool owned;
	union {
		bool b;
		int64_t i;
		double d;
		struct { const char *ptr; size_t len; } str;
		struct { const float *ptr; size_t len; } f32;
		struct { const uint8_t *ptr; size_t len; } bytes;
	} as;
} egfx_val_t;

typedef struct {
	const char *key; /* Elisp keyword name without leading colon */
	egfx_val_t value;
} egfx_kv_t;

typedef struct {
	float bg_rgba[4];
	double mouse_x;
	double mouse_y;
	bool mouse_down;
	double scale;
	int phys_w;
	int phys_h;
	bool transparent;
	egfx_fit_mode_t fit_mode;
	egfx_filter_mode_t filter_mode;
} egfx_surface_state_t;

typedef struct egfx_surface egfx_surface_t;
typedef struct egfx_provider_vtable egfx_provider_vtable_t;

/* Host API table supplied by egfx-core via `(egfx-abi-handle)'. */
typedef struct {
	uint32_t abi_version;
	uint32_t struct_size;

	bool (*register_provider)(const egfx_provider_vtable_t *vtable);
	void (*request_redraw)(egfx_surface_t *surf);
	void (*report_presented)(egfx_surface_t *surf);
	bool (*get_raw_handle)(egfx_surface_t *surf, egfx_raw_window_handle_t *out);
	bool (*upload_pixels)(egfx_surface_t *surf, const uint8_t *bytes,
	                      int width, int height, int stride,
	                      egfx_pixel_format_t format);
	void (*push_input_event)(egfx_surface_t *surf, const egfx_input_event_t *ev);

	void (*emit_event)(egfx_surface_t *surf, const char *event_type,
	                   const egfx_kv_t *fields, size_t nfields);
	bool (*run_on_gpu)(egfx_surface_t *surf, bool (*fn)(void *ctx), void *ctx);
	double (*now_sec)(void);
	void (*get_surface_state)(egfx_surface_t *surf, egfx_surface_state_t *out);
} egfx_host_api_t;

/* Provider callback table implemented uniformly by built-in and external renderers. */
struct egfx_provider_vtable {
	uint32_t abi_version;
	const char *name;

	void *(*create)(egfx_surface_t *surf, const egfx_host_api_t *host,
	                const egfx_gpu_desc_t *gpu, const char *init_args);
	void (*resize)(void *user, int phys_w, int phys_h, double scale);
	/* Called on the active GPU presentation thread.  When visible is false,
	   providers should skip drawing while advancing internal clocks if needed.
	   Return true when the provider presented directly to the native swapchain,
	   or false to let `egfx' present pixels staged via `host->upload_pixels'.
	   Set `render = NULL' for GPU-less native child-view container providers
	   (e.g. OS WebView hosts): L0 creates only the OS container view on the UI
	   thread (`gpu->api == EGFX_GPU_NONE') and exposes it via `get_raw_handle'. */
	bool (*render)(void *user, int phys_w, int phys_h, bool visible);
	bool (*grab_rgba)(void *user, int w, int h, uint8_t *dst_rgba);
	void (*on_input)(void *user, const egfx_input_event_t *ev);
	void (*destroy)(void *user);

	bool (*needs_redraw)(void *user); /* NULL => redraw every vsync tick */
	bool (*call)(void *user, const char *method,
	             const egfx_val_t *args, size_t nargs,
	             egfx_val_t *out_result, char *err_buf, size_t err_cap);
};

#ifdef __cplusplus
}
#endif

#endif /* EGFX_ABI_H */
