/* egfx_host_linux.c --- Native Linux GPU host (X11 & Wayland) for egfx  -*- c-file-style: "linux" -*-

   Zero -dev header dependencies: dynamically resolves libX11, libXext,
   libEGL/libOpenGL (GLVND), libwayland-client, libwayland-egl, and in-process
   GTK4/GTK3 (GDK4/GDK3) symbols at runtime.

   Supports:
   - X11 (classic X11 Emacs and PGTK Emacs on X11): outer clip Window + inner
     GL Window for undistorted partial scrolling, XShape input pass-through and
     bounding hole-punching, EGL on a dedicated render thread.
   - Wayland (native PGTK Emacs, GTK3 or GTK4): desynchronized wl_subsurface +
     wl_egl_window + EGL on a dedicated render thread with empty input wl_region
     for pass-through, using modern `wl_proxy_marshal_flags' with automatic
     fallback to legacy `wl_proxy_marshal*' on older libwayland-client.

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#define _GNU_SOURCE
#include "egfx_internal.h"

#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef unsigned long XID;
typedef XID Window;
typedef XID Colormap;
typedef XID Pixmap;
typedef int XBool;
typedef struct _XDisplay Display;

typedef struct {
	void *ext_data;
	unsigned long visualid;
	int c_class;
	unsigned long red_mask, green_mask, blue_mask;
	int bits_per_rgb;
	int map_entries;
} XVisual;

typedef struct {
	XVisual *visual;
	unsigned long visualid;
	int screen;
	int depth;
	int c_class;
	unsigned long red_mask, green_mask, blue_mask;
	int colormap_size;
	int bits_per_rgb;
} XVisualInfo;

typedef struct {
	Pixmap background_pixmap;
	unsigned long background_pixel;
	Pixmap border_pixmap;
	unsigned long border_pixel;
	int bit_gravity;
	int win_gravity;
	int backing_store;
	unsigned long backing_planes;
	unsigned long backing_pixel;
	XBool save_under;
	long event_mask;
	long do_not_propagate_mask;
	XBool override_redirect;
	Colormap colormap;
	XID cursor;
} XSetWindowAttributes;

typedef struct {
	short x, y;
	unsigned short width, height;
} XRectangle;

typedef struct {
	int type;
	unsigned long serial;
	XBool send_event;
	Display *display;
	Window window;
	Window root;
	Window subwindow;
	unsigned long time;
	int x, y;
	int x_root, y_root;
	unsigned int state;
	unsigned int detail; /* keycode or button */
	XBool same_screen;
} lx_xinput_ev_t;

typedef union {
	int type;
	lx_xinput_ev_t in;
	long pad[24];
} lx_xevent_t;

#define LX_KEY_PRESS       2
#define LX_KEY_RELEASE     3
#define LX_BUTTON_PRESS    4
#define LX_BUTTON_RELEASE  5
#define LX_MOTION_NOTIFY   6
#define LX_MASK_KEY_PRESS  (1L << 0)
#define LX_MASK_KEY_REL    (1L << 1)
#define LX_MASK_BTN_PRESS  (1L << 2)
#define LX_MASK_BTN_REL    (1L << 3)
#define LX_MASK_MOTION     (1L << 6)
#define LX_REVERT_PARENT   2

#define LX_NONE            0L
#define LX_INPUT_OUTPUT    1
#define LX_ALLOC_NONE      0
#define LX_CW_BACK_PIXMAP  (1UL << 0)
#define LX_CW_BORDER_PIX   (1UL << 3)
#define LX_CW_COLORMAP     (1UL << 13)
#define LX_VISUAL_ID_MASK  0x1L
#define LX_SHAPE_SET       0
#define LX_SHAPE_SUBTRACT  3
#define LX_SHAPE_BOUNDING  0
#define LX_SHAPE_INPUT     2

typedef void *EGLDisplay;
typedef void *EGLConfig;
typedef void *EGLSurface;
typedef void *EGLContext;
typedef unsigned int EGLBoolean;
typedef unsigned int EGLenum;
typedef int32_t EGLint;
typedef intptr_t EGLAttrib;

#define LX_EGL_NO_DISPLAY                   ((EGLDisplay) 0)
#define LX_EGL_NO_CONTEXT                   ((EGLContext) 0)
#define LX_EGL_NO_SURFACE                   ((EGLSurface) 0)
#define LX_EGL_SURFACE_TYPE                 0x3033
#define LX_EGL_WINDOW_BIT                   0x0004
#define LX_EGL_RENDERABLE_TYPE              0x3040
#define LX_EGL_OPENGL_BIT                   0x0008
#define LX_EGL_OPENGL_API                   0x30A2
#define LX_EGL_RED_SIZE                     0x3024
#define LX_EGL_GREEN_SIZE                   0x3023
#define LX_EGL_BLUE_SIZE                    0x3022
#define LX_EGL_ALPHA_SIZE                   0x3021
#define LX_EGL_NATIVE_VISUAL_ID             0x302E
#define LX_EGL_NONE                         0x3038
#define LX_EGL_CONTEXT_MAJOR_VERSION        0x3098
#define LX_EGL_CONTEXT_MINOR_VERSION        0x30FB
#define LX_EGL_CONTEXT_OPENGL_PROFILE_MASK  0x30FD
#define LX_EGL_CONTEXT_OPENGL_CORE_BIT      0x00000001
#define LX_EGL_PLATFORM_X11_KHR             0x31D5
#define LX_EGL_PLATFORM_WAYLAND_KHR         0x31D8

typedef struct GList {
	void *data;
	struct GList *next;
	struct GList *prev;
} GList;

struct wl_display;
struct wl_proxy;
struct wl_egl_window;

struct wl_interface {
	const char *name;
	int version;
	int method_count;
	const void *methods;
	int event_count;
	const void *events;
};

struct wl_registry_listener {
	void (*global)(void *data, struct wl_proxy *reg, uint32_t name,
	               const char *interface, uint32_t version);
	void (*global_remove)(void *data, struct wl_proxy *reg, uint32_t name);
};

typedef struct {
	int loaded;
	bool is_gtk4;
	void *x11, *xext, *egl, *gl, *wl_client, *wl_egl;
	void *gtk4, *gtk, *gdk, *glib, *gobject, *gio;

	Display *(*XOpenDisplay)(const char *);
	int (*XCloseDisplay)(Display *);
	int (*XDefaultScreen)(Display *);
	Window (*XRootWindow)(Display *, int);
	XVisualInfo *(*XGetVisualInfo)(Display *, long, XVisualInfo *, int *);
	Colormap (*XCreateColormap)(Display *, Window, XVisual *, int);
	int (*XFreeColormap)(Display *, Colormap);
	Window (*XCreateWindow)(Display *, Window, int, int, unsigned int, unsigned int,
	                        unsigned int, int, unsigned int, XVisual *,
	                        unsigned long, XSetWindowAttributes *);
	int (*XDestroyWindow)(Display *, Window);
	int (*XMoveResizeWindow)(Display *, Window, int, int, unsigned int, unsigned int);
	int (*XMapWindow)(Display *, Window);
	int (*XUnmapWindow)(Display *, Window);
	int (*XRaiseWindow)(Display *, Window);
	int (*XFlush)(Display *);
	int (*XFree)(void *);
	int (*XReparentWindow)(Display *, Window, Window, int, int);
	int (*XSelectInput)(Display *, Window, long);
	int (*XPending)(Display *);
	int (*XNextEvent)(Display *, lx_xevent_t *);
	int (*XSetInputFocus)(Display *, Window, int, unsigned long);
	XID (*XCreateFontCursor)(Display *, unsigned int);
	int (*XDefineCursor)(Display *, Window, XID);
	int (*XUndefineCursor)(Display *, Window);
	int (*XFreeCursor)(Display *, XID);

	void (*XShapeCombineRectangles)(Display *, Window, int, int, int,
	                                XRectangle *, int, int, int);

	EGLDisplay (*eglGetDisplay)(void *);
	EGLDisplay (*eglGetPlatformDisplay)(EGLenum, void *, const EGLAttrib *);
	EGLBoolean (*eglInitialize)(EGLDisplay, EGLint *, EGLint *);
	EGLBoolean (*eglTerminate)(EGLDisplay);
	EGLBoolean (*eglBindAPI)(EGLenum);
	EGLBoolean (*eglChooseConfig)(EGLDisplay, const EGLint *, EGLConfig *, EGLint, EGLint *);
	EGLBoolean (*eglGetConfigAttrib)(EGLDisplay, EGLConfig, EGLint, EGLint *);
	EGLSurface (*eglCreateWindowSurface)(EGLDisplay, EGLConfig, uintptr_t, const EGLint *);
	EGLBoolean (*eglDestroySurface)(EGLDisplay, EGLSurface);
	EGLContext (*eglCreateContext)(EGLDisplay, EGLConfig, EGLContext, const EGLint *);
	EGLBoolean (*eglDestroyContext)(EGLDisplay, EGLContext);
	EGLBoolean (*eglMakeCurrent)(EGLDisplay, EGLSurface, EGLSurface, EGLContext);
	EGLBoolean (*eglSwapBuffers)(EGLDisplay, EGLSurface);
	EGLBoolean (*eglSwapInterval)(EGLDisplay, EGLint);
	void *(*eglGetProcAddress)(const char *);

	/* Shared GTK3/GTK4 symbols */
	const char *(*gtk_window_get_title)(void *);
	int (*gtk_widget_get_visible)(void *);
	int (*gtk_window_is_active)(void *);
	const char *(*g_type_name)(uintptr_t);
	void (*g_object_unref)(void *);
	struct wl_display *(*gdk_wayland_display_get_wl_display)(void *);

	/* GTK3 / GDK3 symbols */
	GList *(*gtk_window_list_toplevels)(void);
	int (*gtk_widget_get_allocated_width)(void *);
	int (*gtk_widget_get_allocated_height)(void *);
	void *(*gtk_widget_get_window)(void *);
	void *(*gdk_window_get_display)(void *);
	int (*gdk_window_get_scale_factor)(void *);
	void (*g_list_free)(GList *);
	unsigned long (*gdk_x11_window_get_xid)(void *);
	struct wl_proxy *(*gdk_wayland_window_get_wl_surface)(void *);

	/* GTK4 / GDK4 / GListModel symbols */
	void *(*gtk_window_get_toplevels)(void);
	unsigned int (*g_list_model_get_n_items)(void *);
	void *(*g_list_model_get_item)(void *, unsigned int);
	int (*gtk_widget_get_width)(void *);
	int (*gtk_widget_get_height)(void *);
	void *(*gtk_native_get_surface)(void *);
	void *(*gdk_surface_get_display)(void *);
	int (*gdk_surface_get_scale_factor)(void *);
	unsigned long (*gdk_x11_surface_get_xid)(void *);
	struct wl_proxy *(*gdk_wayland_surface_get_wl_surface)(void *);

	int (*wl_display_roundtrip)(struct wl_display *);
	int (*wl_display_flush)(struct wl_display *);
	int (*wl_proxy_add_listener)(struct wl_proxy *, void (**)(void), void *);
	void (*wl_proxy_destroy)(struct wl_proxy *);
	uint32_t (*wl_proxy_get_version)(struct wl_proxy *);
	struct wl_proxy *(*wl_proxy_marshal_flags)(
		struct wl_proxy *, uint32_t, const struct wl_interface *,
		uint32_t, uint32_t, ...);
	void (*wl_proxy_marshal)(struct wl_proxy *, uint32_t, ...);
	struct wl_proxy *(*wl_proxy_marshal_constructor)(
		struct wl_proxy *, uint32_t, const struct wl_interface *, ...);
	struct wl_proxy *(*wl_proxy_marshal_constructor_versioned)(
		struct wl_proxy *, uint32_t, const struct wl_interface *, uint32_t, ...);
	const struct wl_interface *wl_registry_iface;
	const struct wl_interface *wl_compositor_iface;
	const struct wl_interface *wl_subcompositor_iface;
	const struct wl_interface *wl_surface_iface;
	const struct wl_interface *wl_subsurface_iface;
	const struct wl_interface *wl_region_iface;

	struct wl_egl_window *(*wl_egl_window_create)(struct wl_proxy *, int, int);
	void (*wl_egl_window_resize)(struct wl_egl_window *, int, int, int, int);
	void (*wl_egl_window_destroy)(struct wl_egl_window *);
} egfx_lx_libs_t;

#define LX_WL_MARSHAL_FLAG_DESTROY (1u << 0)

static egfx_lx_libs_t g_lx;

static void *
lx_dlopen_any (const char *const *names, int flags)
{
	for (int i = 0; names[i]; i++) {
		void *h = dlopen(names[i], flags);
		if (h)
			return h;
	}
	return NULL;
}

static void
lx_ensure_libs (void)
{
	if (g_lx.loaded)
		return;
	g_lx.loaded = 1;

	static const char *const x11_n[]  = { "libX11.so.6", "libX11.so", NULL };
	static const char *const xext_n[] = { "libXext.so.6", "libXext.so", NULL };
	static const char *const egl_n[]  = { "libEGL.so.1", "libEGL.so", NULL };
	static const char *const gl_n[]   = { "libOpenGL.so.0", "libGL.so.1", "libGL.so", NULL };
	static const char *const wl_n[]   = { "libwayland-client.so.0", "libwayland-client.so", NULL };
	static const char *const wleg_n[] = { "libwayland-egl.so.1", "libwayland-egl.so", NULL };
	static const char *const gtk4_n[] = { "libgtk-4.so.1", "libgtk-4.so", NULL };
	static const char *const gtk_n[]  = { "libgtk-3.so.0", "libgtk-3.so", NULL };
	static const char *const gdk_n[]  = { "libgdk-3.so.0", "libgdk-3.so", NULL };
	static const char *const glb_n[]  = { "libglib-2.0.so.0", "libglib-2.0.so", NULL };
	static const char *const gob_n[]  = { "libgobject-2.0.so.0", "libgobject-2.0.so", NULL };
	static const char *const gio_n[]  = { "libgio-2.0.so.0", "libgio-2.0.so", NULL };

	g_lx.x11       = lx_dlopen_any(x11_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.xext      = lx_dlopen_any(xext_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.egl       = lx_dlopen_any(egl_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.gl        = lx_dlopen_any(gl_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.wl_client = lx_dlopen_any(wl_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.wl_egl    = lx_dlopen_any(wleg_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.gtk4      = lx_dlopen_any(gtk4_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.gtk       = lx_dlopen_any(gtk_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.gdk       = lx_dlopen_any(gdk_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.glib      = lx_dlopen_any(glb_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.gobject   = lx_dlopen_any(gob_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.gio       = lx_dlopen_any(gio_n, RTLD_LAZY | RTLD_NOLOAD);
	g_lx.is_gtk4   = (g_lx.gtk4 != NULL);

#define SYM(lib, f, n) do { if (lib) *(void **) (&g_lx.f) = dlsym((lib), (n)); } while (0)
#define PSYM(lib, f, n) do { \
	void *_p = (lib) ? dlsym((lib), (n)) : NULL; \
	if (!_p) _p = dlsym(RTLD_DEFAULT, (n)); \
	*(void **) (&g_lx.f) = _p; \
} while (0)
	SYM(g_lx.x11, XOpenDisplay, "XOpenDisplay");
	SYM(g_lx.x11, XCloseDisplay, "XCloseDisplay");
	SYM(g_lx.x11, XDefaultScreen, "XDefaultScreen");
	SYM(g_lx.x11, XRootWindow, "XRootWindow");
	SYM(g_lx.x11, XGetVisualInfo, "XGetVisualInfo");
	SYM(g_lx.x11, XCreateColormap, "XCreateColormap");
	SYM(g_lx.x11, XFreeColormap, "XFreeColormap");
	SYM(g_lx.x11, XCreateWindow, "XCreateWindow");
	SYM(g_lx.x11, XDestroyWindow, "XDestroyWindow");
	SYM(g_lx.x11, XMoveResizeWindow, "XMoveResizeWindow");
	SYM(g_lx.x11, XMapWindow, "XMapWindow");
	SYM(g_lx.x11, XUnmapWindow, "XUnmapWindow");
	SYM(g_lx.x11, XRaiseWindow, "XRaiseWindow");
	SYM(g_lx.x11, XFlush, "XFlush");
	SYM(g_lx.x11, XFree, "XFree");
	SYM(g_lx.x11, XReparentWindow, "XReparentWindow");
	SYM(g_lx.x11, XSelectInput, "XSelectInput");
	SYM(g_lx.x11, XPending, "XPending");
	SYM(g_lx.x11, XNextEvent, "XNextEvent");
	SYM(g_lx.x11, XSetInputFocus, "XSetInputFocus");
	SYM(g_lx.x11, XCreateFontCursor, "XCreateFontCursor");
	SYM(g_lx.x11, XDefineCursor, "XDefineCursor");
	SYM(g_lx.x11, XUndefineCursor, "XUndefineCursor");
	SYM(g_lx.x11, XFreeCursor, "XFreeCursor");
	SYM(g_lx.xext, XShapeCombineRectangles, "XShapeCombineRectangles");

	SYM(g_lx.egl, eglGetDisplay, "eglGetDisplay");
	SYM(g_lx.egl, eglGetPlatformDisplay, "eglGetPlatformDisplay");
	SYM(g_lx.egl, eglInitialize, "eglInitialize");
	SYM(g_lx.egl, eglTerminate, "eglTerminate");
	SYM(g_lx.egl, eglBindAPI, "eglBindAPI");
	SYM(g_lx.egl, eglChooseConfig, "eglChooseConfig");
	SYM(g_lx.egl, eglGetConfigAttrib, "eglGetConfigAttrib");
	SYM(g_lx.egl, eglCreateWindowSurface, "eglCreateWindowSurface");
	SYM(g_lx.egl, eglDestroySurface, "eglDestroySurface");
	SYM(g_lx.egl, eglCreateContext, "eglCreateContext");
	SYM(g_lx.egl, eglDestroyContext, "eglDestroyContext");
	SYM(g_lx.egl, eglMakeCurrent, "eglMakeCurrent");
	SYM(g_lx.egl, eglSwapBuffers, "eglSwapBuffers");
	SYM(g_lx.egl, eglSwapInterval, "eglSwapInterval");
	SYM(g_lx.egl, eglGetProcAddress, "eglGetProcAddress");

	void *gtk_active = g_lx.is_gtk4 ? g_lx.gtk4 : g_lx.gtk;
	void *gdk_active = g_lx.is_gtk4 ? g_lx.gtk4 : g_lx.gdk;
	PSYM(gtk_active, gtk_window_get_title, "gtk_window_get_title");
	PSYM(gtk_active, gtk_widget_get_visible, "gtk_widget_get_visible");
	PSYM(gtk_active, gtk_window_is_active, "gtk_window_is_active");
	PSYM(g_lx.gobject, g_type_name, "g_type_name");
	PSYM(g_lx.gobject, g_object_unref, "g_object_unref");
	PSYM(gdk_active, gdk_wayland_display_get_wl_display, "gdk_wayland_display_get_wl_display");

	if (g_lx.is_gtk4) {
		PSYM(g_lx.gtk4, gtk_window_get_toplevels, "gtk_window_get_toplevels");
		PSYM(g_lx.gio, g_list_model_get_n_items, "g_list_model_get_n_items");
		PSYM(g_lx.gio, g_list_model_get_item, "g_list_model_get_item");
		PSYM(g_lx.gtk4, gtk_widget_get_width, "gtk_widget_get_width");
		PSYM(g_lx.gtk4, gtk_widget_get_height, "gtk_widget_get_height");
		PSYM(g_lx.gtk4, gtk_native_get_surface, "gtk_native_get_surface");
		PSYM(g_lx.gtk4, gdk_surface_get_display, "gdk_surface_get_display");
		PSYM(g_lx.gtk4, gdk_surface_get_scale_factor, "gdk_surface_get_scale_factor");
		PSYM(g_lx.gtk4, gdk_x11_surface_get_xid, "gdk_x11_surface_get_xid");
		PSYM(g_lx.gtk4, gdk_wayland_surface_get_wl_surface, "gdk_wayland_surface_get_wl_surface");
	} else {
		PSYM(g_lx.gtk, gtk_window_list_toplevels, "gtk_window_list_toplevels");
		PSYM(g_lx.gtk, gtk_widget_get_allocated_width, "gtk_widget_get_allocated_width");
		PSYM(g_lx.gtk, gtk_widget_get_allocated_height, "gtk_widget_get_allocated_height");
		PSYM(g_lx.gtk, gtk_widget_get_window, "gtk_widget_get_window");
		PSYM(g_lx.gdk, gdk_window_get_display, "gdk_window_get_display");
		PSYM(g_lx.gdk, gdk_window_get_scale_factor, "gdk_window_get_scale_factor");
		PSYM(g_lx.glib, g_list_free, "g_list_free");
		PSYM(g_lx.gdk, gdk_x11_window_get_xid, "gdk_x11_window_get_xid");
		PSYM(g_lx.gdk, gdk_wayland_window_get_wl_surface, "gdk_wayland_window_get_wl_surface");
	}

	SYM(g_lx.wl_client, wl_display_roundtrip, "wl_display_roundtrip");
	SYM(g_lx.wl_client, wl_display_flush, "wl_display_flush");
	SYM(g_lx.wl_client, wl_proxy_add_listener, "wl_proxy_add_listener");
	SYM(g_lx.wl_client, wl_proxy_destroy, "wl_proxy_destroy");
	SYM(g_lx.wl_client, wl_proxy_get_version, "wl_proxy_get_version");
	SYM(g_lx.wl_client, wl_proxy_marshal_flags, "wl_proxy_marshal_flags");
	SYM(g_lx.wl_client, wl_proxy_marshal, "wl_proxy_marshal");
	SYM(g_lx.wl_client, wl_proxy_marshal_constructor, "wl_proxy_marshal_constructor");
	SYM(g_lx.wl_client, wl_proxy_marshal_constructor_versioned, "wl_proxy_marshal_constructor_versioned");
	SYM(g_lx.wl_client, wl_registry_iface, "wl_registry_interface");
	SYM(g_lx.wl_client, wl_compositor_iface, "wl_compositor_interface");
	SYM(g_lx.wl_client, wl_subcompositor_iface, "wl_subcompositor_interface");
	SYM(g_lx.wl_client, wl_surface_iface, "wl_surface_interface");
	SYM(g_lx.wl_client, wl_subsurface_iface, "wl_subsurface_interface");
	SYM(g_lx.wl_client, wl_region_iface, "wl_region_interface");
	SYM(g_lx.wl_egl, wl_egl_window_create, "wl_egl_window_create");
	SYM(g_lx.wl_egl, wl_egl_window_resize, "wl_egl_window_resize");
	SYM(g_lx.wl_egl, wl_egl_window_destroy, "wl_egl_window_destroy");
#undef PSYM
#undef SYM
}

static uint32_t
lx_wl_ver (struct wl_proxy *p)
{
	return (p && g_lx.wl_proxy_get_version) ? g_lx.wl_proxy_get_version(p) : 1u;
}

static struct wl_proxy *
lx_wl_bind (struct wl_proxy *reg, const struct wl_interface *iface,
            uint32_t ver, uint32_t name, const char *iface_name)
{
	if (g_lx.wl_proxy_marshal_flags) {
		return g_lx.wl_proxy_marshal_flags(
			reg, 0, iface, ver, 0, name, iface_name, ver, NULL);
	}
	if (g_lx.wl_proxy_marshal_constructor_versioned) {
		return g_lx.wl_proxy_marshal_constructor_versioned(
			reg, 0, iface, ver, name, iface_name, ver, NULL);
	}
	return NULL;
}

static struct wl_proxy *
lx_wl_new_proxy0 (struct wl_proxy *p, uint32_t opcode, const struct wl_interface *iface)
{
	if (g_lx.wl_proxy_marshal_flags)
		return g_lx.wl_proxy_marshal_flags(p, opcode, iface, lx_wl_ver(p), 0, NULL);
	if (g_lx.wl_proxy_marshal_constructor)
		return g_lx.wl_proxy_marshal_constructor(p, opcode, iface, NULL);
	return NULL;
}

static struct wl_proxy *
lx_wl_get_subsurface (struct wl_proxy *subcomp, struct wl_proxy *surf,
                      struct wl_proxy *parent)
{
	if (g_lx.wl_proxy_marshal_flags) {
		return g_lx.wl_proxy_marshal_flags(
			subcomp, 1, g_lx.wl_subsurface_iface,
			lx_wl_ver(subcomp), 0, NULL, surf, parent);
	}
	if (g_lx.wl_proxy_marshal_constructor) {
		return g_lx.wl_proxy_marshal_constructor(
			subcomp, 1, g_lx.wl_subsurface_iface, NULL, surf, parent);
	}
	return NULL;
}

static void
lx_wl_void0 (struct wl_proxy *p, uint32_t opcode)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(p, opcode, NULL, lx_wl_ver(p), 0);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(p, opcode);
}

static void
lx_wl_destroy_req (struct wl_proxy *p, uint32_t opcode)
{
	if (!p)
		return;
	if (g_lx.wl_proxy_marshal_flags) {
		g_lx.wl_proxy_marshal_flags(
			p, opcode, NULL, lx_wl_ver(p), LX_WL_MARSHAL_FLAG_DESTROY);
		return;
	}
	if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(p, opcode);
	if (g_lx.wl_proxy_destroy)
		g_lx.wl_proxy_destroy(p);
}

static void
lx_wl_set_input_region (struct wl_proxy *surf, struct wl_proxy *rgn)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(surf, 5, NULL, lx_wl_ver(surf), 0, rgn);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(surf, 5, rgn);
}

static void
lx_wl_attach (struct wl_proxy *surf, void *buf, int32_t x, int32_t y)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(surf, 1, NULL, lx_wl_ver(surf), 0, buf, x, y);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(surf, 1, buf, x, y);
}

static void
lx_wl_set_buffer_scale (struct wl_proxy *surf, int32_t scale)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(surf, 8, NULL, lx_wl_ver(surf), 0, scale);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(surf, 8, scale);
}

static void
lx_wl_set_position (struct wl_proxy *subsurf, int32_t x, int32_t y)
{
	if (g_lx.wl_proxy_marshal_flags)
		g_lx.wl_proxy_marshal_flags(subsurf, 1, NULL, lx_wl_ver(subsurf), 0, x, y);
	else if (g_lx.wl_proxy_marshal)
		g_lx.wl_proxy_marshal(subsurf, 1, x, y);
}

static void *
lx_gl_proc (void *ctx, const char *name)
{
	(void) ctx;
	void *p = g_lx.eglGetProcAddress ? g_lx.eglGetProcAddress(name) : NULL;
	if (!p && g_lx.gl)
		p = dlsym(g_lx.gl, name);
	return p ? p : dlsym(RTLD_DEFAULT, name);
}

static bool
lx_has_x11_egl (void)
{
	return g_lx.XOpenDisplay && g_lx.XCloseDisplay && g_lx.XCreateWindow
		&& g_lx.XDestroyWindow && g_lx.XMoveResizeWindow && g_lx.XMapWindow
		&& g_lx.XUnmapWindow && g_lx.XFlush
		&& g_lx.eglGetDisplay && g_lx.eglInitialize && g_lx.eglChooseConfig
		&& g_lx.eglCreateWindowSurface && g_lx.eglCreateContext
		&& g_lx.eglMakeCurrent && g_lx.eglSwapBuffers && g_lx.eglGetProcAddress;
}

static const char *
lx_gtype_name (void *inst)
{
	if (!inst || !g_lx.g_type_name)
		return NULL;
	uintptr_t *klass = *(uintptr_t **) inst;
	return klass ? g_lx.g_type_name(klass[0]) : NULL;
}

static void *
lx_gtk_get_surface (void *gw)
{
	if (!gw)
		return NULL;
	if (g_lx.is_gtk4)
		return g_lx.gtk_native_get_surface ? g_lx.gtk_native_get_surface(gw) : NULL;
	return g_lx.gtk_widget_get_window ? g_lx.gtk_widget_get_window(gw) : NULL;
}

static void *
lx_gtk_surface_get_display (void *gs)
{
	if (!gs)
		return NULL;
	if (g_lx.is_gtk4)
		return g_lx.gdk_surface_get_display ? g_lx.gdk_surface_get_display(gs) : NULL;
	return g_lx.gdk_window_get_display ? g_lx.gdk_window_get_display(gs) : NULL;
}

static int
lx_gtk_surface_get_scale (void *gs)
{
	if (!gs)
		return 1;
	if (g_lx.is_gtk4)
		return g_lx.gdk_surface_get_scale_factor ? g_lx.gdk_surface_get_scale_factor(gs) : 1;
	return g_lx.gdk_window_get_scale_factor ? g_lx.gdk_window_get_scale_factor(gs) : 1;
}

static Window
lx_gtk_surface_get_xid (void *gs)
{
	if (!gs)
		return 0;
	if (g_lx.is_gtk4)
		return g_lx.gdk_x11_surface_get_xid ? (Window) g_lx.gdk_x11_surface_get_xid(gs) : 0;
	return g_lx.gdk_x11_window_get_xid ? (Window) g_lx.gdk_x11_window_get_xid(gs) : 0;
}

static struct wl_proxy *
lx_gtk_surface_get_wl_surface (void *gs)
{
	if (!gs)
		return NULL;
	if (g_lx.is_gtk4)
		return g_lx.gdk_wayland_surface_get_wl_surface ? g_lx.gdk_wayland_surface_get_wl_surface(gs) : NULL;
	return g_lx.gdk_wayland_window_get_wl_surface ? g_lx.gdk_wayland_window_get_wl_surface(gs) : NULL;
}

static double
lx_score_gtk_win (void *w, const char *title_hint, double cw, double ch)
{
	int aw = 0, ah = 0;
	if (g_lx.is_gtk4) {
		aw = g_lx.gtk_widget_get_width ? g_lx.gtk_widget_get_width(w) : 0;
		ah = g_lx.gtk_widget_get_height ? g_lx.gtk_widget_get_height(w) : 0;
	} else {
		aw = g_lx.gtk_widget_get_allocated_width ? g_lx.gtk_widget_get_allocated_width(w) : 0;
		ah = g_lx.gtk_widget_get_allocated_height ? g_lx.gtk_widget_get_allocated_height(w) : 0;
	}
	double score = (cw > 0 && ch > 0) ? (fabs((double) aw - cw) + fabs((double) ah - ch)) : 0.0;
	if (title_hint && title_hint[0] && g_lx.gtk_window_get_title) {
		const char *t = g_lx.gtk_window_get_title(w);
		if (t && strcmp(t, title_hint) == 0) score -= 1000.0;
	}
	if (g_lx.gtk_window_is_active && g_lx.gtk_window_is_active(w))
		score -= 5.0;
	return score;
}

static void *
lx_find_gtk_win (const char *title_hint, double cw, double ch)
{
	if (g_lx.is_gtk4) {
		if (!g_lx.gtk_window_get_toplevels || !g_lx.g_list_model_get_n_items
		    || !g_lx.g_list_model_get_item)
			return NULL;
		void *model = g_lx.gtk_window_get_toplevels();
		if (!model)
			return NULL;
		unsigned int n = g_lx.g_list_model_get_n_items(model);
		void *best = NULL;
		double best_score = 1e18;
		for (unsigned int i = 0; i < n; i++) {
			void *w = g_lx.g_list_model_get_item(model, i);
			if (!w)
				continue;
			bool usable = (!g_lx.gtk_widget_get_visible || g_lx.gtk_widget_get_visible(w))
				&& lx_gtk_get_surface(w) != NULL;
			if (usable) {
				double score = lx_score_gtk_win(w, title_hint, cw, ch);
				if (score < best_score) {
					best_score = score;
					best = w;
				}
			}
			if (g_lx.g_object_unref)
				g_lx.g_object_unref(w);
		}
		return best;
	}
	if (!g_lx.gtk_window_list_toplevels || !g_lx.g_list_free)
		return NULL;
	GList *list = g_lx.gtk_window_list_toplevels();
	void *best = NULL;
	double best_score = 1e18;
	for (GList *it = list; it; it = it->next) {
		void *w = it->data;
		if (!w) continue;
		if (g_lx.gtk_widget_get_visible && !g_lx.gtk_widget_get_visible(w)) continue;
		if (!lx_gtk_get_surface(w)) continue;
		double score = lx_score_gtk_win(w, title_hint, cw, ch);
		if (score < best_score) { best_score = score; best = w; }
	}
	if (list) g_lx.g_list_free(list);
	return best;
}

static bool
lx_is_wayland (void)
{
	if (!g_lx.gdk_wayland_display_get_wl_display || !g_lx.wl_egl_window_create)
		return false;
	void *gw = lx_find_gtk_win(NULL, 0, 0);
	void *gs = lx_gtk_get_surface(gw);
	const char *tn = lx_gtype_name(gs);
	return tn && strstr(tn, "Wayland") != NULL;
}

struct egfx_host {
	egfx_surface_t *surf;
	bool wayland;

	/* X11 dual-window clipping container */
	Display *xdpy;
	Window x_parent;
	Window x_clip;
	Window x_win;
	Colormap x_cmap;
	XID x_cursor;
	int want_cursor_kind;
	int cur_cursor_kind;
	bool x_mapped;

	/* Wayland subsurface */
	struct wl_display *wl_dpy;
	struct wl_proxy *wl_comp;
	struct wl_proxy *wl_subcomp;
	struct wl_proxy *wl_parent;
	struct wl_proxy *wl_surf;
	struct wl_proxy *wl_subsurf;
	struct wl_egl_window *wl_egl_win;
	int wl_scale;
	uint32_t wl_compositor_version;

	/* EGL */
	EGLDisplay egl_dpy;
	EGLConfig egl_cfg;
	EGLContext egl_ctx;
	EGLSurface egl_surf;

	pthread_t thread;
	pthread_mutex_t mu;
	pthread_cond_t cv;
	pthread_cond_t done_cv;
	bool thread_started, init_done, init_ok;
	atomic_int destroyed;
	atomic_int visible;
	atomic_int dirty;

	bool geom_dirty, want_vis;
	Window want_x_parent;
	int want_cx, want_cy, want_cw, want_ch;
	int want_rx, want_ry, want_w, want_h;
	int want_scale;
	egfx_pointer_mode_t want_pointer_mode;
	egfx_keyboard_mode_t want_keyboard_mode;
	egfx_pacing_t want_pacing;
	double want_fps;
	double want_corner_radius;
	int want_hole_count;
	egfx_rect_t want_holes[EGFX_MAX_HOLES];

	bool gl_op_pending, gl_op_done, gl_op_ok;
	bool (*gl_op_fn)(void *);
	void *gl_op_ctx;
	bool grab_pending, grab_done, grab_ok;
	int grab_w, grab_h;
	uint8_t *grab_dst;
};

static void
lx_wl_reg_global (void *data, struct wl_proxy *reg, uint32_t name,
                  const char *iface, uint32_t ver)
{
	egfx_host_t *h = (egfx_host_t *) data;
	if (strcmp(iface, "wl_compositor") == 0 && !h->wl_comp) {
		uint32_t v = ver >= 4 ? 4 : ver;
		h->wl_compositor_version = v;
		h->wl_comp = lx_wl_bind(reg, g_lx.wl_compositor_iface, v, name, iface);
	} else if (strcmp(iface, "wl_subcompositor") == 0 && !h->wl_subcomp) {
		h->wl_subcomp = lx_wl_bind(reg, g_lx.wl_subcompositor_iface, 1, name, iface);
	}
}

static void
lx_wl_reg_remove (void *data, struct wl_proxy *reg, uint32_t name)
{ (void) data; (void) reg; (void) name; }

static uint32_t
lx_x11_mods (unsigned int st)
{
	uint32_t m = 0;
	if (st & (1u << 0)) m |= EGFX_MOD_SHIFT;
	if (st & (1u << 2)) m |= EGFX_MOD_CTRL;
	if (st & (1u << 3)) m |= EGFX_MOD_ALT;
	if (st & (1u << 6)) m |= EGFX_MOD_SUPER;
	return m;
}

static void
lx_drain_x11_events (egfx_host_t *h, egfx_pointer_mode_t pmode,
                     egfx_keyboard_mode_t kmode, int scale)
{
	if (!h || h->wayland || !h->xdpy || !g_lx.XPending || !g_lx.XNextEvent)
		return;
	double sc = scale > 0 ? (double) scale : 1.0;
	while (g_lx.XPending(h->xdpy) > 0) {
		lx_xevent_t xev;
		memset(&xev, 0, sizeof xev);
		g_lx.XNextEvent(h->xdpy, &xev);
		if (pmode == EGFX_POINTER_PASS_THROUGH || !h->surf)
			continue;
		egfx_input_event_t ev;
		memset(&ev, 0, sizeof ev);
		ev.x = (double) xev.in.x / sc;
		ev.y = (double) xev.in.y / sc;
		ev.modifiers = lx_x11_mods(xev.in.state);
		if (xev.type == LX_MOTION_NOTIFY) {
			ev.type = EGFX_EV_POINTER_MOVE;
			egfx_mutex_lock(&h->surf->mu);
			h->surf->mouse_x = ev.x;
			h->surf->mouse_y = ev.y;
			egfx_mutex_unlock(&h->surf->mu);
			egfx_surface_push_event(h->surf, &ev);
		} else if (xev.type == LX_BUTTON_PRESS || xev.type == LX_BUTTON_RELEASE) {
			unsigned int b = xev.in.detail;
			if (xev.type == LX_BUTTON_PRESS && b >= 4 && b <= 7) {
				ev.type = EGFX_EV_WHEEL;
				if (b == 4) ev.dy = 1.0;
				else if (b == 5) ev.dy = -1.0;
				else if (b == 6) ev.dx = -1.0;
				else if (b == 7) ev.dx = 1.0;
				egfx_surface_push_event(h->surf, &ev);
			} else if (b >= 1 && b <= 3) {
				ev.type = (xev.type == LX_BUTTON_PRESS) ? EGFX_EV_POINTER_DOWN : EGFX_EV_POINTER_UP;
				ev.code = b;
				ev.clicks = (xev.type == LX_BUTTON_PRESS) ? 1u : 0u;
				if (xev.type == LX_BUTTON_PRESS && kmode == EGFX_KEYBOARD_RAW && g_lx.XSetInputFocus)
					g_lx.XSetInputFocus(h->xdpy, h->x_win, LX_REVERT_PARENT, 0UL);
				egfx_mutex_lock(&h->surf->mu);
				h->surf->mouse_x = ev.x;
				h->surf->mouse_y = ev.y;
				if (xev.type == LX_BUTTON_PRESS) h->surf->mouse_down = true;
				if (xev.type == LX_BUTTON_RELEASE) h->surf->mouse_down = false;
				egfx_mutex_unlock(&h->surf->mu);
				egfx_surface_push_event(h->surf, &ev);
			}
		} else if ((xev.type == LX_KEY_PRESS || xev.type == LX_KEY_RELEASE)
		           && kmode == EGFX_KEYBOARD_RAW) {
			ev.type = (xev.type == LX_KEY_PRESS) ? EGFX_EV_KEY_DOWN : EGFX_EV_KEY_UP;
			ev.code = xev.in.detail;
			egfx_surface_push_event(h->surf, &ev);
			/* X11 Escape keycode is 9; yield keyboard focus back to parent frame. */
			if (xev.type == LX_KEY_PRESS && xev.in.detail == 9 && ev.modifiers == 0
			    && h->x_parent && g_lx.XSetInputFocus)
				g_lx.XSetInputFocus(h->xdpy, h->x_parent, LX_REVERT_PARENT, 0UL);
		}
	}
}

static void
lx_apply_x11_shapes (egfx_host_t *h, int cw, int ch, int sc,
                     double corner_r, egfx_pointer_mode_t pmode,
                     const egfx_rect_t *holes, int nholes)
{
	if (!g_lx.XShapeCombineRectangles || cw <= 0 || ch <= 0)
		return;
	XRectangle full = { 0, 0, (unsigned short) cw, (unsigned short) ch };
	int rad = (int) llround(corner_r * sc);
	if (rad > cw / 2) rad = cw / 2;
	if (rad > ch / 2) rad = ch / 2;
	if (rad > 1) {
		int max_rects = rad * 2 + 1;
		XRectangle *rects = malloc((size_t) max_rects * sizeof(XRectangle));
		if (rects) {
			int nr = 0;
			for (int y = 0; y < rad; y++) {
				double dy = (double) (rad - y) - 0.5;
				int inset = rad - (int) floor(sqrt(fmax(0.0, (double) rad * rad - dy * dy)));
				if (inset < 0) inset = 0;
				int rw = cw - inset * 2;
				if (rw > 0) {
					rects[nr++] = (XRectangle) { (short) inset, (short) y, (unsigned short) rw, 1 };
					rects[nr++] = (XRectangle) { (short) inset, (short) (ch - 1 - y), (unsigned short) rw, 1 };
				}
			}
			if (ch > rad * 2)
				rects[nr++] = (XRectangle) { 0, (short) rad, (unsigned short) cw, (unsigned short) (ch - rad * 2) };
			g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_BOUNDING,
			                             0, 0, rects, nr, LX_SHAPE_SET, 0);
			free(rects);
		}
	} else {
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_BOUNDING,
		                             0, 0, &full, 1, LX_SHAPE_SET, 0);
	}
	for (int i = 0; i < nholes; i++) {
		XRectangle hr = {
			(short) llround(holes[i].x * sc),
			(short) llround(holes[i].y * sc),
			(unsigned short) llround(holes[i].w * sc),
			(unsigned short) llround(holes[i].h * sc)
		};
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_BOUNDING,
		                             0, 0, &hr, 1, LX_SHAPE_SUBTRACT, 0);
	}
	if (pmode == EGFX_POINTER_PASS_THROUGH) {
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_INPUT, 0, 0, NULL, 0, LX_SHAPE_SET, 0);
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_win,  LX_SHAPE_INPUT, 0, 0, NULL, 0, LX_SHAPE_SET, 0);
	} else {
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_INPUT, 0, 0, &full, 1, LX_SHAPE_SET, 0);
		for (int i = 0; i < nholes; i++) {
			XRectangle hr = {
				(short) llround(holes[i].x * sc),
				(short) llround(holes[i].y * sc),
				(unsigned short) llround(holes[i].w * sc),
				(unsigned short) llround(holes[i].h * sc)
			};
			g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_INPUT,
			                             0, 0, &hr, 1, LX_SHAPE_SUBTRACT, 0);
		}
		XRectangle full_w = { 0, 0, 32767, 32767 };
		g_lx.XShapeCombineRectangles(h->xdpy, h->x_win, LX_SHAPE_INPUT, 0, 0, &full_w, 1, LX_SHAPE_SET, 0);
	}
}

static void *
lx_render_thread (void *arg)
{
	egfx_host_t *h = (egfx_host_t *) arg;
	bool ok = false;

	if (!h->wayland) {
		h->xdpy = g_lx.XOpenDisplay(NULL);
		if (!h->xdpy) goto init_fail;
		h->egl_dpy = g_lx.eglGetPlatformDisplay
			? g_lx.eglGetPlatformDisplay(LX_EGL_PLATFORM_X11_KHR, h->xdpy, NULL)
			: g_lx.eglGetDisplay(h->xdpy);
	} else {
		h->egl_dpy = g_lx.eglGetPlatformDisplay
			? g_lx.eglGetPlatformDisplay(LX_EGL_PLATFORM_WAYLAND_KHR, h->wl_dpy, NULL)
			: g_lx.eglGetDisplay(h->wl_dpy);
	}
	if (h->egl_dpy == LX_EGL_NO_DISPLAY || !g_lx.eglInitialize(h->egl_dpy, NULL, NULL))
		goto init_fail;
	if (g_lx.eglBindAPI)
		g_lx.eglBindAPI(LX_EGL_OPENGL_API);

	EGLint cfg_attrs[] = {
		LX_EGL_SURFACE_TYPE, LX_EGL_WINDOW_BIT,
		LX_EGL_RENDERABLE_TYPE, LX_EGL_OPENGL_BIT,
		LX_EGL_RED_SIZE, 8, LX_EGL_GREEN_SIZE, 8,
		LX_EGL_BLUE_SIZE, 8, LX_EGL_ALPHA_SIZE, 8,
		LX_EGL_NONE
	};
	EGLint ncfg = 0;
	if (!g_lx.eglChooseConfig(h->egl_dpy, cfg_attrs, &h->egl_cfg, 1, &ncfg) || ncfg < 1)
		goto init_fail;

	if (!h->wayland) {
		int scr = g_lx.XDefaultScreen(h->xdpy);
		Window root = g_lx.XRootWindow(h->xdpy, scr);
		EGLint vid = 0;
		g_lx.eglGetConfigAttrib(h->egl_dpy, h->egl_cfg, LX_EGL_NATIVE_VISUAL_ID, &vid);
		XVisualInfo tmpl;
		memset(&tmpl, 0, sizeof tmpl);
		tmpl.visualid = (unsigned long) vid;
		int nvis = 0;
		XVisualInfo *vi = g_lx.XGetVisualInfo(h->xdpy, LX_VISUAL_ID_MASK, &tmpl, &nvis);
		if (!vi || nvis < 1) { if (vi) g_lx.XFree(vi); goto init_fail; }

		h->x_cmap = g_lx.XCreateColormap(h->xdpy, root, vi->visual, LX_ALLOC_NONE);
		XSetWindowAttributes swa;
		memset(&swa, 0, sizeof swa);
		swa.background_pixmap = LX_NONE;
		swa.border_pixel = 0;
		swa.colormap = h->x_cmap;
		unsigned long mask = LX_CW_BACK_PIXMAP | LX_CW_BORDER_PIX | LX_CW_COLORMAP;

		/* Outer clipping container + inner full-size GL child window. */
		h->x_clip = g_lx.XCreateWindow(h->xdpy, root, 0, 0, 1, 1, 0,
		                               vi->depth, LX_INPUT_OUTPUT, vi->visual, mask, &swa);
		h->x_win = g_lx.XCreateWindow(h->xdpy, h->x_clip, 0, 0, 1, 1, 0,
		                              vi->depth, LX_INPUT_OUTPUT, vi->visual, mask, &swa);
		g_lx.XFree(vi);
		if (!h->x_clip || !h->x_win) goto init_fail;
		if (g_lx.XShapeCombineRectangles) {
			g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_INPUT, 0, 0, NULL, 0, LX_SHAPE_SET, 0);
			g_lx.XShapeCombineRectangles(h->xdpy, h->x_win, LX_SHAPE_INPUT, 0, 0, NULL, 0, LX_SHAPE_SET, 0);
		}
		g_lx.XMapWindow(h->xdpy, h->x_win);
		g_lx.XFlush(h->xdpy);
		h->egl_surf = g_lx.eglCreateWindowSurface(h->egl_dpy, h->egl_cfg, (uintptr_t) h->x_win, NULL);
	} else {
		h->egl_surf = g_lx.eglCreateWindowSurface(h->egl_dpy, h->egl_cfg, (uintptr_t) h->wl_egl_win, NULL);
	}
	if (h->egl_surf == LX_EGL_NO_SURFACE)
		goto init_fail;

	EGLint ctx_attrs_33[] = {
		LX_EGL_CONTEXT_MAJOR_VERSION, 3,
		LX_EGL_CONTEXT_MINOR_VERSION, 3,
		LX_EGL_CONTEXT_OPENGL_PROFILE_MASK, LX_EGL_CONTEXT_OPENGL_CORE_BIT,
		LX_EGL_NONE
	};
	EGLint ctx_attrs_32[] = {
		LX_EGL_CONTEXT_MAJOR_VERSION, 3,
		LX_EGL_CONTEXT_MINOR_VERSION, 2,
		LX_EGL_CONTEXT_OPENGL_PROFILE_MASK, LX_EGL_CONTEXT_OPENGL_CORE_BIT,
		LX_EGL_NONE
	};
	h->egl_ctx = g_lx.eglCreateContext(h->egl_dpy, h->egl_cfg, LX_EGL_NO_CONTEXT, ctx_attrs_33);
	if (h->egl_ctx == LX_EGL_NO_CONTEXT)
		h->egl_ctx = g_lx.eglCreateContext(h->egl_dpy, h->egl_cfg, LX_EGL_NO_CONTEXT, ctx_attrs_32);
	if (h->egl_ctx == LX_EGL_NO_CONTEXT) goto init_fail;
	if (!g_lx.eglMakeCurrent(h->egl_dpy, h->egl_surf, h->egl_surf, h->egl_ctx))
		goto init_fail;
	if (g_lx.eglSwapInterval)
		g_lx.eglSwapInterval(h->egl_dpy, 0);

	egfx_gpu_desc_t desc;
	memset(&desc, 0, sizeof desc);
	desc.api = EGFX_GPU_OPENGL;
	desc.gl_get_proc_address = lx_gl_proc;
	h->surf->gpu_desc = desc;
	h->surf->quad = egfx_quad_create(&desc);
	h->surf->gpu_ready = egfx_quad_is_ready(h->surf->quad);
	if (h->surf->gpu_ready && h->surf->vtable && h->surf->vtable->create) {
		h->surf->provider_user = h->surf->vtable->create(
			h->surf, egfx_get_host_api(), &desc, h->surf->init_args);
	}
	ok = h->surf->gpu_ready
		&& (!h->surf->vtable || !h->surf->vtable->create || h->surf->provider_user != NULL);

init_fail:
	pthread_mutex_lock(&h->mu);
	h->init_ok = ok;
	h->init_done = true;
	pthread_cond_broadcast(&h->done_cv);
	pthread_mutex_unlock(&h->mu);
	if (!ok) goto cleanup;

	int cur_w = 1, cur_h = 1, cur_scale = 1;
	bool wl_mapped = false;
	for (;;) {
		pthread_mutex_lock(&h->mu);
		bool vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		bool vsync = vis && h->want_pacing == EGFX_PACING_VSYNC;
		if (!atomic_load_explicit(&h->destroyed, memory_order_acquire)
		    && !h->geom_dirty && !h->grab_pending && !h->gl_op_pending
		    && h->want_cursor_kind == h->cur_cursor_kind
		    && !atomic_load_explicit(&h->dirty, memory_order_acquire)) {
			struct timespec ts;
			clock_gettime(CLOCK_REALTIME, &ts);
			long wait_ns = vsync
				? (long) llround(1e9 / (h->want_fps > 0.0 ? h->want_fps : 60.0))
				: ((vis && !h->wayland && h->want_pointer_mode != EGFX_POINTER_PASS_THROUGH)
				   ? 16000000L
				   : 100000000L);
			ts.tv_nsec += wait_ns;
			while (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
			pthread_cond_timedwait(&h->cv, &h->mu, &ts);
		}
		if (atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
			pthread_mutex_unlock(&h->mu);
			break;
		}
		bool do_geom = h->geom_dirty; h->geom_dirty = false;
		bool wvis = h->want_vis;
		Window wxp = h->want_x_parent;
		int cx = h->want_cx, cy = h->want_cy, cw = h->want_cw, ch = h->want_ch;
		int rx = h->want_rx, ry = h->want_ry, rw = h->want_w, rh = h->want_h;
		int sc = h->want_scale > 0 ? h->want_scale : 1;
		egfx_pointer_mode_t pmode = h->want_pointer_mode;
		egfx_keyboard_mode_t kmode = h->want_keyboard_mode;
		double cradius = h->want_corner_radius;
		int nholes = h->want_hole_count;
		int wcursor = h->want_cursor_kind;
		egfx_rect_t holes[EGFX_MAX_HOLES];
		if (nholes > 0) memcpy(holes, h->want_holes, (size_t) nholes * sizeof(egfx_rect_t));
		bool do_gl_op = h->gl_op_pending; h->gl_op_pending = false;
		bool (*op_fn)(void *) = h->gl_op_fn;
		void *op_ctx = h->gl_op_ctx;
		bool do_grab = h->grab_pending; h->grab_pending = false;
		int gw = h->grab_w, gh = h->grab_h;
		uint8_t *gdst = h->grab_dst;
		pthread_mutex_unlock(&h->mu);

		if (do_geom) {
			if (h->wayland && !wvis && wl_mapped) {
				lx_wl_attach(h->wl_surf, NULL, 0, 0); /* detach buffer */
				lx_wl_void0(h->wl_surf, 6);           /* commit */
				g_lx.wl_display_flush(h->wl_dpy);
				wl_mapped = false;
			}
			if (!h->wayland) {
				if (!wvis) {
					if (h->x_mapped) {
						g_lx.XUnmapWindow(h->xdpy, h->x_clip);
						g_lx.XFlush(h->xdpy);
						h->x_mapped = false;
					}
				} else {
					if (wxp && wxp != h->x_parent) {
						g_lx.XReparentWindow(h->xdpy, h->x_clip, wxp, cx, cy);
						h->x_parent = wxp;
					}
					g_lx.XMoveResizeWindow(h->xdpy, h->x_clip, cx, cy, (unsigned int) cw, (unsigned int) ch);
					g_lx.XMoveResizeWindow(h->xdpy, h->x_win, rx, ry, (unsigned int) rw, (unsigned int) rh);
					lx_apply_x11_shapes(h, cw, ch, sc, cradius, pmode, holes, nholes);
					if (g_lx.XSelectInput) {
						long evmask = 0;
						if (pmode != EGFX_POINTER_PASS_THROUGH)
							evmask |= LX_MASK_MOTION | LX_MASK_BTN_PRESS | LX_MASK_BTN_REL;
						if (kmode == EGFX_KEYBOARD_RAW)
							evmask |= LX_MASK_KEY_PRESS | LX_MASK_KEY_REL;
						g_lx.XSelectInput(h->xdpy, h->x_win, evmask);
					}
					if (!h->x_mapped) {
						g_lx.XMapWindow(h->xdpy, h->x_clip);
						h->x_mapped = true;
					}
					g_lx.XRaiseWindow(h->xdpy, h->x_clip);
					g_lx.XFlush(h->xdpy);
				}
			} else if (wvis && h->wl_egl_win) {
				g_lx.wl_egl_window_resize(h->wl_egl_win, cw, ch, 0, 0);
			}
			int next_w = h->wayland ? cw : rw;
			int next_h = h->wayland ? ch : rh;
			if ((next_w != cur_w || next_h != cur_h || sc != cur_scale)
			    && h->surf && h->surf->vtable && h->surf->vtable->resize
			    && h->surf->provider_user && next_w > 0 && next_h > 0) {
				h->surf->vtable->resize(h->surf->provider_user, next_w, next_h, (double) sc);
			}
			cur_w = next_w;
			cur_h = next_h;
			cur_scale = sc;
		}

		lx_drain_x11_events(h, pmode, kmode, cur_scale);

		if (!h->wayland && h->xdpy && h->x_win && wcursor != h->cur_cursor_kind) {
			h->cur_cursor_kind = wcursor;
			if (h->x_cursor && g_lx.XFreeCursor) {
				g_lx.XFreeCursor(h->xdpy, h->x_cursor);
				h->x_cursor = 0;
			}
			unsigned int shape = 0;
			switch (wcursor) {
			case 1: shape = 60u;  break; /* XC_hand2 */
			case 2: shape = 152u; break; /* XC_xterm */
			case 3: shape = 108u; break; /* XC_sb_h_double_arrow */
			case 4: shape = 116u; break; /* XC_sb_v_double_arrow */
			case 5: shape = 52u;  break; /* XC_fleur */
			default: shape = 0u;  break;
			}
			if (shape > 0 && g_lx.XCreateFontCursor && g_lx.XDefineCursor) {
				h->x_cursor = g_lx.XCreateFontCursor(h->xdpy, shape);
				if (h->x_cursor)
					g_lx.XDefineCursor(h->xdpy, h->x_win, h->x_cursor);
			} else if (g_lx.XUndefineCursor) {
				g_lx.XUndefineCursor(h->xdpy, h->x_win);
			}
			g_lx.XFlush(h->xdpy);
		}

		if (do_gl_op && op_fn) {
			bool cok = op_fn(op_ctx);
			pthread_mutex_lock(&h->mu);
			h->gl_op_ok = cok;
			h->gl_op_done = true;
			pthread_cond_broadcast(&h->done_cv);
			pthread_mutex_unlock(&h->mu);
		}

		if (do_grab) {
			bool gok = egfx_core_grab_rgba(h->surf, gw, gh, gdst);
			pthread_mutex_lock(&h->mu);
			h->grab_ok = gok;
			h->grab_done = true;
			pthread_cond_broadcast(&h->done_cv);
			pthread_mutex_unlock(&h->mu);
		}

		bool was_dirty = atomic_exchange_explicit(&h->dirty, 0, memory_order_acq_rel) != 0;
		bool active_vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		if (active_vis && cur_w > 0 && cur_h > 0
		    && (was_dirty || do_geom || (vsync && egfx_core_needs_redraw(h->surf)))) {
			egfx_mutex_lock(&h->surf->mu);
			h->surf->phys_w = cur_w;
			h->surf->phys_h = cur_h;
			h->surf->scale = (double) cur_scale;
			egfx_mutex_unlock(&h->surf->mu);
			if (h->wayland && h->wl_scale != cur_scale) {
				lx_wl_set_buffer_scale(h->wl_surf, cur_scale);
				h->wl_scale = cur_scale;
			}
			if (egfx_core_render_surface(h->surf, 0, cur_w, cur_h)) {
				if (g_lx.eglSwapBuffers(h->egl_dpy, h->egl_surf)) {
					wl_mapped = h->wayland;
					atomic_fetch_add_explicit(&h->surf->frames, 1, memory_order_relaxed);
				}
			}
		} else if (!active_vis && was_dirty && h->surf->vtable
		           && h->surf->vtable->render && h->surf->provider_user) {
			h->surf->vtable->render(h->surf->provider_user, 0, 0, 0, false);
		}
	}

cleanup:
	if (h->surf) {
		if (h->surf->vtable && h->surf->vtable->destroy && h->surf->provider_user) {
			h->surf->vtable->destroy(h->surf->provider_user);
			h->surf->provider_user = NULL;
		}
		if (h->surf->quad) { egfx_quad_destroy(h->surf->quad); h->surf->quad = NULL; }
	}
	if (h->egl_dpy != LX_EGL_NO_DISPLAY) {
		g_lx.eglMakeCurrent(h->egl_dpy, LX_EGL_NO_SURFACE, LX_EGL_NO_SURFACE, LX_EGL_NO_CONTEXT);
		if (h->egl_surf != LX_EGL_NO_SURFACE) g_lx.eglDestroySurface(h->egl_dpy, h->egl_surf);
		if (h->egl_ctx != LX_EGL_NO_CONTEXT)  g_lx.eglDestroyContext(h->egl_dpy, h->egl_ctx);
		/* Wayland canvases borrow GTK's connection and share its EGLDisplay. */
		if (!h->wayland)
			g_lx.eglTerminate(h->egl_dpy);
	}
	if (h->xdpy) {
		if (h->x_cursor && g_lx.XFreeCursor) {
			g_lx.XFreeCursor(h->xdpy, h->x_cursor);
			h->x_cursor = 0;
		}
		if (h->x_win)  g_lx.XDestroyWindow(h->xdpy, h->x_win);
		if (h->x_clip) g_lx.XDestroyWindow(h->xdpy, h->x_clip);
		if (h->x_cmap) g_lx.XFreeColormap(h->xdpy, h->x_cmap);
		g_lx.XCloseDisplay(h->xdpy);
	}
	return NULL;
}

void
egfx_host_get_caps (egfx_platform_caps_t *out)
{
	if (!out) return;
	lx_ensure_libs();
	bool wl = lx_is_wayland();
	out->platform = wl ? EGFX_PLATFORM_WAYLAND : EGFX_PLATFORM_X11;
	out->platform_name = "linux";
	out->display_name = wl ? "wayland" : "x11";
	out->gpu_api_name = "egl-opengl";
	out->supports_transparent = true;
	out->supports_region_mask = !wl && (g_lx.XShapeCombineRectangles != NULL);
	out->supports_gestures = false;
	out->supports_capture_keys = !wl && (g_lx.XSelectInput != NULL);
}

bool
egfx_host_platform_available (void)
{
	lx_ensure_libs();
	if (lx_is_wayland()) return true;
	const char *d = getenv("DISPLAY");
	if (d && d[0] && lx_has_x11_egl()) {
		Display *t = g_lx.XOpenDisplay(NULL);
		if (t) { g_lx.XCloseDisplay(t); return true; }
	}
	return false;
}

egfx_host_t *
egfx_host_create (egfx_surface_t *surf)
{
	lx_ensure_libs();
	bool wl = lx_is_wayland();
	if (!wl && !egfx_host_platform_available())
		return NULL;
	egfx_host_t *h = calloc(1, sizeof *h);
	if (!h) return NULL;
	h->surf = surf;
	h->wayland = wl;
	h->wl_scale = 1;
	h->want_scale = 1;
	atomic_init(&h->destroyed, 0);
	atomic_init(&h->visible, 0);
	atomic_init(&h->dirty, 0);
	pthread_mutex_init(&h->mu, NULL);
	pthread_cond_init(&h->cv, NULL);
	pthread_cond_init(&h->done_cv, NULL);

	if (wl) {
		void *gw = lx_find_gtk_win(NULL, 0, 0);
		void *gs = lx_gtk_get_surface(gw);
		void *gd = lx_gtk_surface_get_display(gs);
		h->wl_dpy = gd ? g_lx.gdk_wayland_display_get_wl_display(gd) : NULL;
		h->wl_parent = lx_gtk_surface_get_wl_surface(gs);
		if (!h->wl_dpy || !h->wl_parent) goto fail;

		struct wl_proxy *reg = lx_wl_new_proxy0(
			(struct wl_proxy *) h->wl_dpy, 1, g_lx.wl_registry_iface);
		if (!reg) goto fail;
		static const struct wl_registry_listener lst = { lx_wl_reg_global, lx_wl_reg_remove };
		g_lx.wl_proxy_add_listener(reg, (void (**)(void)) &lst, h);
		g_lx.wl_display_roundtrip(h->wl_dpy);
		g_lx.wl_proxy_destroy(reg);
		if (!h->wl_comp || !h->wl_subcomp) goto fail;

		h->wl_surf = lx_wl_new_proxy0(h->wl_comp, 0, g_lx.wl_surface_iface);
		if (!h->wl_surf) goto fail;
		struct wl_proxy *rgn = lx_wl_new_proxy0(h->wl_comp, 1, g_lx.wl_region_iface);
		if (rgn) {
			lx_wl_set_input_region(h->wl_surf, rgn);
			lx_wl_destroy_req(rgn, 0);
		}
		h->wl_subsurf = lx_wl_get_subsurface(h->wl_subcomp, h->wl_surf, h->wl_parent);
		if (!h->wl_subsurf) goto fail;
		lx_wl_void0(h->wl_subsurf, 5); /* set_desync */
		lx_wl_void0(h->wl_surf, 6);    /* commit */
		g_lx.wl_display_flush(h->wl_dpy);
		h->wl_egl_win = g_lx.wl_egl_window_create(h->wl_surf, 1, 1);
		if (!h->wl_egl_win) goto fail;
	}

	if (pthread_create(&h->thread, NULL, lx_render_thread, h) != 0)
		goto fail;
	h->thread_started = true;

	pthread_mutex_lock(&h->mu);
	while (!h->init_done)
		pthread_cond_wait(&h->done_cv, &h->mu);
	bool ok = h->init_ok;
	pthread_mutex_unlock(&h->mu);
	if (!ok) goto fail;
	return h;

fail:
	egfx_host_destroy(h);
	return NULL;
}

bool
egfx_host_configure (egfx_host_t *h, uint64_t window_id, const char *title_hint,
                     double outer_left, double outer_top,
                     double content_w, double content_h, bool is_child,
                     const egfx_surface_config_t *cfg)
{
	(void) outer_left; (void) outer_top; (void) is_child;
	if (!h || !cfg || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;

	double x = cfg->x, y = cfg->y, w = cfg->w, hh = cfg->h;
	double cx = (cfg->clip_w > 0 && cfg->clip_h > 0) ? cfg->clip_x : x;
	double cy = (cfg->clip_w > 0 && cfg->clip_h > 0) ? cfg->clip_y : y;
	double cw = (cfg->clip_w > 0 && cfg->clip_h > 0) ? cfg->clip_w : w;
	double ch = (cfg->clip_w > 0 && cfg->clip_h > 0) ? cfg->clip_h : hh;
	double vx1 = fmax(x, cx), vy1 = fmax(y, cy);
	double vx2 = fmin(x + w, cx + cw), vy2 = fmin(y + hh, cy + ch);
	double vw = vx2 - vx1, vh = vy2 - vy1;
	bool vis = cfg->visible && vw >= 1.0 && vh >= 1.0;

	Window target_xid = (!h->wayland && window_id > 0 && window_id <= 0xFFFFFFFFULL)
		? (Window) window_id : 0;
	int sc = 1;
	if (!h->wayland && !target_xid) {
		void *gw = lx_find_gtk_win(title_hint, content_w, content_h);
		void *gs = lx_gtk_get_surface(gw);
		if (gs) {
			target_xid = lx_gtk_surface_get_xid(gs);
			sc = lx_gtk_surface_get_scale(gs);
		}
	} else if (h->wayland && vis) {
		void *gw = lx_find_gtk_win(title_hint, content_w, content_h);
		void *gs = lx_gtk_get_surface(gw);
		if (gs && h->wl_compositor_version >= 3)
			sc = lx_gtk_surface_get_scale(gs);
		/* The position is applied by the next parent commit. Only the
		   render thread commits the child, with its buffer and scale. */
		lx_wl_set_position(h->wl_subsurf, (int32_t) llround(vx1), (int32_t) llround(vy1));
		g_lx.wl_display_flush(h->wl_dpy);
	}
	if (sc < 1) sc = 1;

	atomic_store_explicit(&h->visible, vis ? 1 : 0, memory_order_release);
	pthread_mutex_lock(&h->mu);
	h->want_vis = vis;
	h->want_x_parent = target_xid;
	h->want_cx = (int) llround(vx1 * sc);
	h->want_cy = (int) llround(vy1 * sc);
	/* A Wayland buffer must be an exact multiple of its scale.
	   Use the same logical rounding for bounds as for the position. */
	h->want_cw = h->wayland ? (int) (llround(vx2) - llround(vx1)) * sc
	                        : (int) llround(vw * sc);
	h->want_ch = h->wayland ? (int) (llround(vy2) - llround(vy1)) * sc
	                        : (int) llround(vh * sc);
	h->want_rx = (int) llround((x - vx1) * sc);
	h->want_ry = (int) llround((y - vy1) * sc);
	h->want_w  = (int) llround(w * sc);
	h->want_h  = (int) llround(hh * sc);
	h->want_scale = sc;
	h->want_pointer_mode = cfg->pointer_mode;
	h->want_keyboard_mode = cfg->keyboard_mode;
	h->want_pacing = cfg->pacing;
	h->want_fps = cfg->max_fps;
	h->want_corner_radius = cfg->corner_radius;
	h->want_hole_count = cfg->hole_count;
	if (cfg->hole_count > 0)
		memcpy(h->want_holes, cfg->holes, (size_t) cfg->hole_count * sizeof(egfx_rect_t));
	h->geom_dirty = true;
	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	pthread_cond_signal(&h->cv);
	pthread_mutex_unlock(&h->mu);
	return true;
}

void
egfx_host_request_redraw (egfx_host_t *h)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	pthread_mutex_lock(&h->mu);
	pthread_cond_signal(&h->cv);
	pthread_mutex_unlock(&h->mu);
}

bool
egfx_host_run_on_gl (egfx_host_t *h, bool (*fn)(void *ctx), void *ctx)
{
	if (!h || !fn || !h->thread_started
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	pthread_mutex_lock(&h->mu);
	h->gl_op_fn = fn;
	h->gl_op_ctx = ctx;
	h->gl_op_done = false;
	h->gl_op_ok = false;
	h->gl_op_pending = true;
	pthread_cond_signal(&h->cv);
	struct timespec until;
	clock_gettime(CLOCK_REALTIME, &until);
	until.tv_sec += 2;
	while (!h->gl_op_done && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		if (pthread_cond_timedwait(&h->done_cv, &h->mu, &until) == ETIMEDOUT)
			break;
	}
	bool ok = h->gl_op_done && h->gl_op_ok;
	pthread_mutex_unlock(&h->mu);
	return ok;
}

bool
egfx_host_grab_rgba (egfx_host_t *h, int w, int h_px, uint8_t *dst_rgba)
{
	if (!h || !h->thread_started || !dst_rgba || w <= 0 || h_px <= 0
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	pthread_mutex_lock(&h->mu);
	h->grab_w = w; h->grab_h = h_px; h->grab_dst = dst_rgba;
	h->grab_done = false; h->grab_ok = false; h->grab_pending = true;
	pthread_cond_signal(&h->cv);
	struct timespec until;
	clock_gettime(CLOCK_REALTIME, &until);
	until.tv_sec += 2;
	while (!h->grab_done && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		if (pthread_cond_timedwait(&h->done_cv, &h->mu, &until) == ETIMEDOUT)
			break;
	}
	bool ok = h->grab_done && h->grab_ok;
	h->grab_dst = NULL;
	pthread_mutex_unlock(&h->mu);
	return ok;
}

bool
egfx_host_get_raw_handle (egfx_host_t *h, egfx_raw_window_handle_t *out)
{
	if (!h || !out || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	memset(out, 0, sizeof *out);
	if (h->wayland) {
		out->platform = EGFX_PLATFORM_WAYLAND;
		out->handle.wayland.wl_display = h->wl_dpy;
		out->handle.wayland.wl_surface = h->wl_surf;
	} else {
		out->platform = EGFX_PLATFORM_X11;
		out->handle.x11.display = h->xdpy;
		out->handle.x11.window = h->x_win;
	}
	return true;
}

void
egfx_host_destroy (egfx_host_t *h)
{
	if (!h) return;
	if (atomic_exchange_explicit(&h->destroyed, 1, memory_order_acq_rel) != 0)
		return;
	atomic_store_explicit(&h->visible, 0, memory_order_release);
	pthread_mutex_lock(&h->mu);
	pthread_cond_broadcast(&h->cv);
	pthread_cond_broadcast(&h->done_cv);
	pthread_mutex_unlock(&h->mu);
	if (h->thread_started) {
		pthread_join(h->thread, NULL);
		h->thread_started = false;
	}
	if (h->wl_egl_win) g_lx.wl_egl_window_destroy(h->wl_egl_win);
	if (h->wl_subsurf) lx_wl_destroy_req(h->wl_subsurf, 0);
	if (h->wl_surf)    lx_wl_destroy_req(h->wl_surf, 0);
	if (h->wl_subcomp) lx_wl_destroy_req(h->wl_subcomp, 0);
	if (h->wl_comp)    g_lx.wl_proxy_destroy(h->wl_comp);
	if (h->wl_dpy)     g_lx.wl_display_flush(h->wl_dpy);
	pthread_cond_destroy(&h->done_cv);
	pthread_cond_destroy(&h->cv);
	pthread_mutex_destroy(&h->mu);
	free(h);
}

void
egfx_host_set_cursor (egfx_host_t *h, int cursor_kind)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	pthread_mutex_lock(&h->mu);
	if (h->want_cursor_kind != cursor_kind) {
		h->want_cursor_kind = cursor_kind;
		pthread_cond_signal(&h->cv);
	}
	pthread_mutex_unlock(&h->mu);
}
