/* egfx_host_linux.c --- Native Linux Vulkan host (X11 & Wayland) for egfx  -*- c-file-style: "linux" -*-

   Zero -dev header dependencies: dynamically resolves libX11, libXext,
   libvulkan.so.1, libwayland-client, and in-process GTK4/GTK3 (GDK4/GDK3)
   symbols at runtime. Zero EGL / OpenGL / libwayland-egl dependencies.

   Supports:
   - X11 (classic X11 Emacs and PGTK Emacs on X11): outer clip Window + inner
     Vulkan Window for undistorted partial scrolling, 32-bit ARGB TrueColor
     visual when available, XShape input pass-through and bounding
     hole-punching, VK_KHR_xlib_surface on a dedicated render thread.
   - Wayland (native PGTK Emacs, GTK3 or GTK4): desynchronized wl_subsurface +
     VK_KHR_wayland_surface directly on wl_surface with empty input wl_region
     for pass-through, using modern `wl_proxy_marshal_flags' with automatic
     fallback to legacy `wl_proxy_marshal*' on older libwayland-client.

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#define _GNU_SOURCE
#include "egfx_internal.h"
#include "egfx_vk_mini.h"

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
#define LX_TRUE_COLOR      4
#define LX_CW_BACK_PIXMAP  (1UL << 0)
#define LX_CW_BORDER_PIX   (1UL << 3)
#define LX_CW_COLORMAP     (1UL << 13)
#define LX_SHAPE_SET       0
#define LX_SHAPE_SUBTRACT  3
#define LX_SHAPE_BOUNDING  0
#define LX_SHAPE_INPUT     2

typedef struct GList {
	void *data;
	struct GList *next;
	struct GList *prev;
} GList;

struct wl_display;
struct wl_proxy;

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
	void *x11, *xext, *vulkan, *wl_client;
	void *gtk4, *gtk, *gdk, *glib, *gobject, *gio;

	Display *(*XOpenDisplay)(const char *);
	int (*XCloseDisplay)(Display *);
	int (*XDefaultScreen)(Display *);
	Window (*XRootWindow)(Display *, int);
	int (*XDefaultDepth)(Display *, int);
	XVisual *(*XDefaultVisual)(Display *, int);
	int (*XMatchVisualInfo)(Display *, int, int, int, XVisualInfo *);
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

	PFN_vkGetInstanceProcAddr vkGetInstanceProcAddr;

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
	void *(*gtk_box_new)(int, int);
	uintptr_t (*gtk_container_get_type)(void);
	int (*g_type_check_instance_is_a)(void *, uintptr_t);
	GList *(*gtk_container_get_children)(void *);
	void (*gtk_container_remove)(void *, void *);
	void (*gtk_fixed_put)(void *, void *, int, int);
	void (*gtk_fixed_move)(void *, void *, int, int);
	void (*gtk_widget_set_size_request)(void *, int, int);
	void (*gtk_widget_show)(void *);
	void (*gtk_widget_hide)(void *);
	void (*gtk_widget_destroy)(void *);
	void *(*gtk_widget_get_parent)(void *);
	int (*gtk_widget_is_ancestor)(void *, void *);
	void (*gtk_widget_grab_focus)(void *);
	void *(*gtk_window_get_focus)(void *);
	void *(*g_object_ref_sink)(void *);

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
} egfx_lx_libs_t;

#define LX_WL_MARSHAL_FLAG_DESTROY (1u << 0)

static egfx_lx_libs_t g_lx;

/* Process-wide shared Vulkan 1.0 instance + device singleton. */
typedef struct {
	bool attempted;
	bool ready;
	bool has_xlib;
	bool has_wayland;
	VkInstance instance;
	VkPhysicalDevice phys_dev;
	VkDevice device;
	VkQueue queue;
	uint32_t qfam;
	PFN_vkGetInstanceProcAddr vkGetInstanceProcAddr;
	PFN_vkGetDeviceProcAddr vkGetDeviceProcAddr;
	PFN_vkCreateXlibSurfaceKHR vkCreateXlibSurfaceKHR;
	PFN_vkCreateWaylandSurfaceKHR vkCreateWaylandSurfaceKHR;
	PFN_vkDestroySurfaceKHR vkDestroySurfaceKHR;
	PFN_vkGetPhysicalDeviceSurfaceSupportKHR vkGetPhysicalDeviceSurfaceSupportKHR;
} egfx_lx_vk_t;

static pthread_mutex_t g_vk_mu = PTHREAD_MUTEX_INITIALIZER;
static egfx_lx_vk_t g_vk;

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
	static const char *const vk_n[]   = { "libvulkan.so.1", "libvulkan.so", NULL };
	static const char *const wl_n[]   = { "libwayland-client.so.0", "libwayland-client.so", NULL };
	static const char *const gtk4_n[] = { "libgtk-4.so.1", "libgtk-4.so", NULL };
	static const char *const gtk_n[]  = { "libgtk-3.so.0", "libgtk-3.so", NULL };
	static const char *const gdk_n[]  = { "libgdk-3.so.0", "libgdk-3.so", NULL };
	static const char *const glb_n[]  = { "libglib-2.0.so.0", "libglib-2.0.so", NULL };
	static const char *const gob_n[]  = { "libgobject-2.0.so.0", "libgobject-2.0.so", NULL };
	static const char *const gio_n[]  = { "libgio-2.0.so.0", "libgio-2.0.so", NULL };

	g_lx.x11       = lx_dlopen_any(x11_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.xext      = lx_dlopen_any(xext_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.vulkan    = lx_dlopen_any(vk_n, RTLD_LAZY | RTLD_LOCAL);
	g_lx.wl_client = lx_dlopen_any(wl_n, RTLD_LAZY | RTLD_LOCAL);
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
	SYM(g_lx.x11, XDefaultDepth, "XDefaultDepth");
	SYM(g_lx.x11, XDefaultVisual, "XDefaultVisual");
	SYM(g_lx.x11, XMatchVisualInfo, "XMatchVisualInfo");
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
	SYM(g_lx.vulkan, vkGetInstanceProcAddr, "vkGetInstanceProcAddr");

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
		PSYM(g_lx.gtk, gtk_box_new, "gtk_box_new");
		PSYM(g_lx.gtk, gtk_container_get_type, "gtk_container_get_type");
		PSYM(g_lx.gobject, g_type_check_instance_is_a, "g_type_check_instance_is_a");
		PSYM(g_lx.gtk, gtk_container_get_children, "gtk_container_get_children");
		PSYM(g_lx.gtk, gtk_container_remove, "gtk_container_remove");
		PSYM(g_lx.gtk, gtk_fixed_put, "gtk_fixed_put");
		PSYM(g_lx.gtk, gtk_fixed_move, "gtk_fixed_move");
		PSYM(g_lx.gtk, gtk_widget_set_size_request, "gtk_widget_set_size_request");
		PSYM(g_lx.gtk, gtk_widget_show, "gtk_widget_show");
		PSYM(g_lx.gtk, gtk_widget_hide, "gtk_widget_hide");
		PSYM(g_lx.gtk, gtk_widget_destroy, "gtk_widget_destroy");
		PSYM(g_lx.gtk, gtk_widget_get_parent, "gtk_widget_get_parent");
		PSYM(g_lx.gtk, gtk_widget_is_ancestor, "gtk_widget_is_ancestor");
		PSYM(g_lx.gtk, gtk_widget_grab_focus, "gtk_widget_grab_focus");
		PSYM(g_lx.gtk, gtk_window_get_focus, "gtk_window_get_focus");
		PSYM(g_lx.gobject, g_object_ref_sink, "g_object_ref_sink");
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
#undef PSYM
#undef SYM
}

/* -------------------------------------------------------------------------
   Process-wide shared Vulkan 1.0 Instance & Device setup
   ------------------------------------------------------------------------- */

static bool
lx_ensure_vulkan (void)
{
	lx_ensure_libs();
	pthread_mutex_lock(&g_vk_mu);
	if (g_vk.attempted) {
		bool ok = g_vk.ready;
		pthread_mutex_unlock(&g_vk_mu);
		return ok;
	}
	g_vk.attempted = true;
	PFN_vkGetInstanceProcAddr gipa = g_lx.vkGetInstanceProcAddr;
	if (!gipa) {
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}
	PFN_vkEnumerateInstanceExtensionProperties enum_inst_ext =
		(PFN_vkEnumerateInstanceExtensionProperties)
		gipa(NULL, "vkEnumerateInstanceExtensionProperties");
	PFN_vkCreateInstance create_inst =
		(PFN_vkCreateInstance) gipa(NULL, "vkCreateInstance");
	if (!enum_inst_ext || !create_inst) {
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	uint32_t ext_cnt = 0;
	enum_inst_ext(NULL, &ext_cnt, NULL);
	bool has_surface = false, has_xlib = false, has_wayland = false;
	if (ext_cnt > 0) {
		VkExtensionProperties *exts = calloc(ext_cnt, sizeof *exts);
		if (exts && enum_inst_ext(NULL, &ext_cnt, exts) == VK_SUCCESS) {
			for (uint32_t i = 0; i < ext_cnt; i++) {
				if (strcmp(exts[i].extensionName, "VK_KHR_surface") == 0)
					has_surface = true;
				else if (strcmp(exts[i].extensionName, "VK_KHR_xlib_surface") == 0)
					has_xlib = true;
				else if (strcmp(exts[i].extensionName, "VK_KHR_wayland_surface") == 0)
					has_wayland = true;
			}
		}
		free(exts);
	}
	if (!has_surface || (!has_xlib && !has_wayland)) {
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	const char *req_exts[3];
	uint32_t nreq = 0;
	req_exts[nreq++] = "VK_KHR_surface";
	if (has_xlib)    req_exts[nreq++] = "VK_KHR_xlib_surface";
	if (has_wayland) req_exts[nreq++] = "VK_KHR_wayland_surface";

	VkApplicationInfo app;
	memset(&app, 0, sizeof app);
	app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
	app.pApplicationName = "egfx";
	app.applicationVersion = VK_MAKE_VERSION(1, 0, 0);
	app.pEngineName = "egfx";
	app.engineVersion = VK_MAKE_VERSION(1, 0, 0);
	app.apiVersion = VK_MAKE_VERSION(1, 0, 0);

	VkInstanceCreateInfo ici;
	memset(&ici, 0, sizeof ici);
	ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
	ici.pApplicationInfo = &app;
	ici.enabledExtensionCount = nreq;
	ici.ppEnabledExtensionNames = req_exts;

	VkInstance inst = NULL;
	if (create_inst(&ici, NULL, &inst) != VK_SUCCESS || !inst) {
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	PFN_vkDestroyInstance destroy_inst =
		(PFN_vkDestroyInstance) gipa(inst, "vkDestroyInstance");
	PFN_vkEnumeratePhysicalDevices enum_pdevs =
		(PFN_vkEnumeratePhysicalDevices) gipa(inst, "vkEnumeratePhysicalDevices");
	PFN_vkGetPhysicalDeviceProperties get_props =
		(PFN_vkGetPhysicalDeviceProperties) gipa(inst, "vkGetPhysicalDeviceProperties");
	PFN_vkGetPhysicalDeviceQueueFamilyProperties get_qprops =
		(PFN_vkGetPhysicalDeviceQueueFamilyProperties)
		gipa(inst, "vkGetPhysicalDeviceQueueFamilyProperties");
	PFN_vkEnumerateDeviceExtensionProperties enum_dev_ext =
		(PFN_vkEnumerateDeviceExtensionProperties)
		gipa(inst, "vkEnumerateDeviceExtensionProperties");
	PFN_vkCreateDevice create_dev =
		(PFN_vkCreateDevice) gipa(inst, "vkCreateDevice");
	PFN_vkGetDeviceProcAddr gdpa =
		(PFN_vkGetDeviceProcAddr) gipa(inst, "vkGetDeviceProcAddr");
	PFN_vkGetDeviceQueue get_queue =
		(PFN_vkGetDeviceQueue) gipa(inst, "vkGetDeviceQueue");

	if (!enum_pdevs || !get_props || !get_qprops || !enum_dev_ext
	    || !create_dev || !gdpa || !get_queue) {
		if (destroy_inst) destroy_inst(inst, NULL);
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	uint32_t npdev = 0;
	enum_pdevs(inst, &npdev, NULL);
	if (npdev == 0) {
		if (destroy_inst) destroy_inst(inst, NULL);
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}
	VkPhysicalDevice *pdevs = calloc(npdev, sizeof *pdevs);
	if (!pdevs || enum_pdevs(inst, &npdev, pdevs) != VK_SUCCESS) {
		free(pdevs);
		if (destroy_inst) destroy_inst(inst, NULL);
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	VkPhysicalDevice best_pd = NULL;
	uint32_t best_qfam = 0;
	int best_score = -1;

	for (uint32_t i = 0; i < npdev; i++) {
		/* Must support VK_KHR_swapchain. */
		uint32_t dext_cnt = 0;
		enum_dev_ext(pdevs[i], NULL, &dext_cnt, NULL);
		bool has_sc = false;
		if (dext_cnt > 0) {
			VkExtensionProperties *dexts = calloc(dext_cnt, sizeof *dexts);
			if (dexts && enum_dev_ext(pdevs[i], NULL, &dext_cnt, dexts) == VK_SUCCESS) {
				for (uint32_t j = 0; j < dext_cnt; j++) {
					if (strcmp(dexts[j].extensionName, "VK_KHR_swapchain") == 0) {
						has_sc = true;
						break;
					}
				}
			}
			free(dexts);
		}
		if (!has_sc)
			continue;

		/* Must have a graphics queue family. */
		uint32_t qcnt = 0;
		get_qprops(pdevs[i], &qcnt, NULL);
		if (qcnt == 0)
			continue;
		VkQueueFamilyProperties *qprops = calloc(qcnt, sizeof *qprops);
		int qfam = -1;
		if (qprops) {
			get_qprops(pdevs[i], &qcnt, qprops);
			for (uint32_t q = 0; q < qcnt; q++) {
				if ((qprops[q].queueFlags & VK_QUEUE_GRAPHICS_BIT)
				    && qprops[q].queueCount > 0) {
					qfam = (int) q;
					break;
				}
			}
			free(qprops);
		}
		if (qfam < 0)
			continue;

		VkPhysicalDeviceProperties props;
		memset(&props, 0, sizeof props);
		get_props(pdevs[i], &props);
		int score = 100;
		switch (props.deviceType) {
		case VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU:   score = 1000; break;
		case VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: score = 500;  break;
		case VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU:    score = 200;  break;
		case VK_PHYSICAL_DEVICE_TYPE_CPU:            score = 50;   break;
		default:                                     score = 100;  break;
		}
		if (score > best_score) {
			best_score = score;
			best_pd = pdevs[i];
			best_qfam = (uint32_t) qfam;
		}
	}
	free(pdevs);

	if (!best_pd) {
		if (destroy_inst) destroy_inst(inst, NULL);
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	float qprio = 1.0f;
	VkDeviceQueueCreateInfo dqci;
	memset(&dqci, 0, sizeof dqci);
	dqci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
	dqci.queueFamilyIndex = best_qfam;
	dqci.queueCount = 1;
	dqci.pQueuePriorities = &qprio;

	static const char *const dev_exts[] = { "VK_KHR_swapchain" };
	VkDeviceCreateInfo dci;
	memset(&dci, 0, sizeof dci);
	dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
	dci.queueCreateInfoCount = 1;
	dci.pQueueCreateInfos = &dqci;
	dci.enabledExtensionCount = 1;
	dci.ppEnabledExtensionNames = dev_exts;

	VkDevice dev = NULL;
	if (create_dev(best_pd, &dci, NULL, &dev) != VK_SUCCESS || !dev) {
		if (destroy_inst) destroy_inst(inst, NULL);
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	VkQueue queue = NULL;
	get_queue(dev, best_qfam, 0, &queue);
	if (!queue) {
		PFN_vkDestroyDevice destroy_dev = (PFN_vkDestroyDevice) gdpa(dev, "vkDestroyDevice");
		if (destroy_dev) destroy_dev(dev, NULL);
		if (destroy_inst) destroy_inst(inst, NULL);
		pthread_mutex_unlock(&g_vk_mu);
		return false;
	}

	g_vk.instance = inst;
	g_vk.phys_dev = best_pd;
	g_vk.device = dev;
	g_vk.queue = queue;
	g_vk.qfam = best_qfam;
	g_vk.has_xlib = has_xlib;
	g_vk.has_wayland = has_wayland;
	g_vk.vkGetInstanceProcAddr = gipa;
	g_vk.vkGetDeviceProcAddr = gdpa;
	g_vk.vkCreateXlibSurfaceKHR =
		(PFN_vkCreateXlibSurfaceKHR) gipa(inst, "vkCreateXlibSurfaceKHR");
	g_vk.vkCreateWaylandSurfaceKHR =
		(PFN_vkCreateWaylandSurfaceKHR) gipa(inst, "vkCreateWaylandSurfaceKHR");
	g_vk.vkDestroySurfaceKHR =
		(PFN_vkDestroySurfaceKHR) gipa(inst, "vkDestroySurfaceKHR");
	g_vk.vkGetPhysicalDeviceSurfaceSupportKHR =
		(PFN_vkGetPhysicalDeviceSurfaceSupportKHR)
		gipa(inst, "vkGetPhysicalDeviceSurfaceSupportKHR");
	g_vk.ready = true;
	pthread_mutex_unlock(&g_vk_mu);
	return true;
}

/* -------------------------------------------------------------------------
   Wayland client marshalling helpers
   ------------------------------------------------------------------------- */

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

static bool
lx_has_x11_vk (void)
{
	return g_lx.XOpenDisplay && g_lx.XCloseDisplay && g_lx.XCreateWindow
		&& g_lx.XDestroyWindow && g_lx.XMoveResizeWindow && g_lx.XMapWindow
		&& g_lx.XUnmapWindow && g_lx.XFlush
		&& lx_ensure_vulkan() && g_vk.has_xlib && g_vk.vkCreateXlibSurfaceKHR;
}

/* -------------------------------------------------------------------------
   GTK3 / GTK4 window discovery
   ------------------------------------------------------------------------- */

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
	if (!g_lx.gdk_wayland_display_get_wl_display || !g_lx.wl_client)
		return false;
	void *gw = lx_find_gtk_win(NULL, 0, 0);
	void *gs = lx_gtk_get_surface(gw);
	const char *tn = lx_gtype_name(gs);
	return tn && strstr(tn, "Wayland") != NULL;
}

static void *
lx_find_gtk_fixed_rec (void *widget, int depth, void **fallback_fixed)
{
	if (!widget || depth > 8)
		return NULL;
	const char *tn = lx_gtype_name(widget);
	if (tn) {
		if (strcmp(tn, "EmacsFixed") == 0)
			return widget;
		if (strcmp(tn, "GtkFixed") == 0 && !*fallback_fixed)
			*fallback_fixed = widget;
	}
	if (!g_lx.gtk_container_get_type || !g_lx.g_type_check_instance_is_a
	    || !g_lx.gtk_container_get_children || !g_lx.g_list_free)
		return NULL;
	if (!g_lx.g_type_check_instance_is_a(widget, g_lx.gtk_container_get_type()))
		return NULL;
	GList *kids = g_lx.gtk_container_get_children(widget);
	void *found = NULL;
	for (GList *it = kids; it && !found; it = it->next)
		found = lx_find_gtk_fixed_rec(it->data, depth + 1, fallback_fixed);
	if (kids)
		g_lx.g_list_free(kids);
	return found;
}

static void *
lx_find_gtk_fixed (void *gtk_win)
{
	void *fallback = NULL;
	void *exact = lx_find_gtk_fixed_rec(gtk_win, 0, &fallback);
	return exact ? exact : fallback;
}

struct egfx_host {
	egfx_surface_t *surf;
	bool wayland;
	bool native_container;

	/* GTK3 native child-widget container (PGTK Wayland / X11-GTK3) */
	void *gtk_win;
	void *gtk_parent_fixed;
	void *gtk_box;
	int gtk_x, gtk_y, gtk_w, gtk_h, gtk_scale;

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
	int wl_scale;
	uint32_t wl_compositor_version;

	/* Vulkan WSI surface */
	VkSurfaceKHR vk_surface;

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

	bool gpu_op_pending, gpu_op_done, gpu_op_ok;
	bool (*gpu_op_fn)(void *);
	void *gpu_op_ctx;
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

	if (!lx_ensure_vulkan())
		goto init_fail;

	if (!h->wayland) {
		h->xdpy = g_lx.XOpenDisplay(NULL);
		if (!h->xdpy || !g_vk.vkCreateXlibSurfaceKHR)
			goto init_fail;
		int scr = g_lx.XDefaultScreen(h->xdpy);
		Window root = g_lx.XRootWindow(h->xdpy, scr);

		int depth = 0;
		XVisual *vis = NULL;
		XVisualInfo vi;
		memset(&vi, 0, sizeof vi);
		if (g_lx.XMatchVisualInfo
		    && g_lx.XMatchVisualInfo(h->xdpy, scr, 32, LX_TRUE_COLOR, &vi)) {
			depth = vi.depth;
			vis = vi.visual;
		} else if (g_lx.XDefaultDepth && g_lx.XDefaultVisual) {
			depth = g_lx.XDefaultDepth(h->xdpy, scr);
			vis = g_lx.XDefaultVisual(h->xdpy, scr);
		}
		if (!vis || depth <= 0)
			goto init_fail;

		h->x_cmap = g_lx.XCreateColormap(h->xdpy, root, vis, LX_ALLOC_NONE);
		XSetWindowAttributes swa;
		memset(&swa, 0, sizeof swa);
		swa.background_pixmap = LX_NONE;
		swa.border_pixel = 0;
		swa.colormap = h->x_cmap;
		unsigned long mask = LX_CW_BACK_PIXMAP | LX_CW_BORDER_PIX | LX_CW_COLORMAP;

		/* Outer clipping container + inner full-size Vulkan child window. */
		h->x_clip = g_lx.XCreateWindow(h->xdpy, root, 0, 0, 2, 2, 0,
		                               depth, LX_INPUT_OUTPUT, vis, mask, &swa);
		h->x_win = g_lx.XCreateWindow(h->xdpy, h->x_clip, 0, 0, 2, 2, 0,
		                              depth, LX_INPUT_OUTPUT, vis, mask, &swa);
		if (!h->x_clip || !h->x_win)
			goto init_fail;
		if (g_lx.XShapeCombineRectangles) {
			g_lx.XShapeCombineRectangles(h->xdpy, h->x_clip, LX_SHAPE_INPUT, 0, 0, NULL, 0, LX_SHAPE_SET, 0);
			g_lx.XShapeCombineRectangles(h->xdpy, h->x_win,  LX_SHAPE_INPUT, 0, 0, NULL, 0, LX_SHAPE_SET, 0);
		}
		g_lx.XMapWindow(h->xdpy, h->x_win);
		g_lx.XFlush(h->xdpy);

		VkXlibSurfaceCreateInfoKHR sci;
		memset(&sci, 0, sizeof sci);
		sci.sType = VK_STRUCTURE_TYPE_XLIB_SURFACE_CREATE_INFO_KHR;
		sci.dpy = h->xdpy;
		sci.window = h->x_win;
		if (g_vk.vkCreateXlibSurfaceKHR(g_vk.instance, &sci, NULL, &h->vk_surface) != VK_SUCCESS
		    || h->vk_surface == VK_NULL_HANDLE)
			goto init_fail;
	} else {
		if (!g_vk.vkCreateWaylandSurfaceKHR)
			goto init_fail;
		VkWaylandSurfaceCreateInfoKHR sci;
		memset(&sci, 0, sizeof sci);
		sci.sType = VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR;
		sci.display = h->wl_dpy;
		sci.surface = h->wl_surf;
		if (g_vk.vkCreateWaylandSurfaceKHR(g_vk.instance, &sci, NULL, &h->vk_surface) != VK_SUCCESS
		    || h->vk_surface == VK_NULL_HANDLE)
			goto init_fail;
	}

	if (g_vk.vkGetPhysicalDeviceSurfaceSupportKHR) {
		VkBool32 sup = VK_FALSE;
		if (g_vk.vkGetPhysicalDeviceSurfaceSupportKHR(
			    g_vk.phys_dev, g_vk.qfam, h->vk_surface, &sup) != VK_SUCCESS || !sup)
			goto init_fail;
	}

	egfx_gpu_desc_t desc;
	memset(&desc, 0, sizeof desc);
	desc.api = EGFX_GPU_VULKAN;
	desc.vk_instance = g_vk.instance;
	desc.vk_physical_device = g_vk.phys_dev;
	desc.vk_device = g_vk.device;
	desc.vk_queue = g_vk.queue;
	desc.vk_queue_family = g_vk.qfam;
	desc.vk_surface = h->vk_surface;
	desc.vk_get_instance_proc_addr = (void *) g_vk.vkGetInstanceProcAddr;
	desc.vk_get_device_proc_addr = (void *) g_vk.vkGetDeviceProcAddr;
	h->surf->gpu_desc = desc;

	if (h->surf->vtable && h->surf->vtable->create) {
		h->surf->provider_user = h->surf->vtable->create(
			h->surf, egfx_get_host_api(), &desc, h->surf->init_args);
	}
	h->surf->gpu_ready = (!h->surf->vtable || !h->surf->vtable->create
	                      || h->surf->provider_user != NULL);
	ok = h->surf->gpu_ready;

init_fail:
	pthread_mutex_lock(&h->mu);
	h->init_ok = ok;
	h->init_done = true;
	pthread_cond_broadcast(&h->done_cv);
	pthread_mutex_unlock(&h->mu);
	if (!ok) goto cleanup;

	int cur_w = 2, cur_h = 2, cur_scale = 1;
	bool wl_mapped = false;
	for (;;) {
		pthread_mutex_lock(&h->mu);
		bool vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		bool vsync = vis && h->want_pacing == EGFX_PACING_VSYNC;
		if (!atomic_load_explicit(&h->destroyed, memory_order_acquire)
		    && !h->geom_dirty && !h->grab_pending && !h->gpu_op_pending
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
		bool do_gpu_op = h->gpu_op_pending; h->gpu_op_pending = false;
		bool (*op_fn)(void *) = h->gpu_op_fn;
		void *op_ctx = h->gpu_op_ctx;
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
			}
			int next_w = h->wayland ? cw : rw;
			int next_h = h->wayland ? ch : rh;
			if ((next_w != cur_w || next_h != cur_h || sc != cur_scale)
			    && h->surf && next_w > 0 && next_h > 0) {
				egfx_core_resize_surface(h->surf, next_w, next_h, (double) sc);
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

		if (do_gpu_op && op_fn) {
			bool cok = op_fn(op_ctx);
			pthread_mutex_lock(&h->mu);
			h->gpu_op_ok = cok;
			h->gpu_op_done = true;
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
			if (egfx_core_render_surface(h->surf, cur_w, cur_h)) {
				wl_mapped = h->wayland;
				atomic_fetch_add_explicit(&h->surf->frames, 1, memory_order_relaxed);
			}
		} else if (!active_vis && was_dirty && h->surf->vtable
		           && h->surf->vtable->render && h->surf->provider_user) {
			h->surf->vtable->render(h->surf->provider_user, 0, 0, false);
		}
	}

cleanup:
	/* Vulkan spec: destroy swapchain/provider BEFORE VkSurfaceKHR,
	   and VkSurfaceKHR BEFORE native X11 Window / Wayland surface. */
	if (h->surf) {
		if (h->surf->vtable && h->surf->vtable->destroy && h->surf->provider_user) {
			h->surf->vtable->destroy(h->surf->provider_user);
			h->surf->provider_user = NULL;
		}
		egfx_core_destroy_blitter(h->surf);
	}
	if (h->vk_surface != VK_NULL_HANDLE && g_vk.vkDestroySurfaceKHR) {
		g_vk.vkDestroySurfaceKHR(g_vk.instance, h->vk_surface, NULL);
		h->vk_surface = VK_NULL_HANDLE;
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
	out->gpu_api_name = "vulkan";
	out->supports_transparent = true;
	out->supports_region_mask = !wl && (g_lx.XShapeCombineRectangles != NULL);
	out->supports_gestures = false;
	out->supports_capture_keys = !wl && (g_lx.XSelectInput != NULL);
}

bool
egfx_host_platform_available (void)
{
	lx_ensure_libs();
	if (!lx_ensure_vulkan())
		return false;
	if (lx_is_wayland())
		return g_vk.has_wayland && g_vk.vkCreateWaylandSurfaceKHR != NULL;
	const char *d = getenv("DISPLAY");
	if (d && d[0] && lx_has_x11_vk()) {
		Display *t = g_lx.XOpenDisplay(NULL);
		if (t) { g_lx.XCloseDisplay(t); return true; }
	}
	return false;
}

bool
egfx_host_native_container_available (void)
{
	lx_ensure_libs();
	if (g_lx.is_gtk4)
		return false;
	if (!g_lx.gtk_window_list_toplevels || !g_lx.gtk_box_new
	    || !g_lx.gtk_fixed_put || !g_lx.gtk_fixed_move
	    || !g_lx.gtk_widget_set_size_request || !g_lx.gtk_widget_show
	    || !g_lx.gtk_widget_hide || !g_lx.gtk_widget_destroy
	    || !g_lx.g_object_ref_sink)
		return false;
	void *gw = lx_find_gtk_win(NULL, 0, 0);
	return gw != NULL && lx_find_gtk_fixed(gw) != NULL;
}

static void
lx_gtk_restore_emacs_focus (egfx_host_t *h)
{
	if (!h || !h->gtk_win || !h->gtk_box
	    || !g_lx.gtk_window_get_focus || !g_lx.gtk_widget_is_ancestor
	    || !g_lx.gtk_widget_grab_focus)
		return;
	void *foc = g_lx.gtk_window_get_focus(h->gtk_win);
	if (foc && (foc == h->gtk_box || g_lx.gtk_widget_is_ancestor(foc, h->gtk_box))) {
		void *target = h->gtk_parent_fixed ? h->gtk_parent_fixed : h->gtk_win;
		g_lx.gtk_widget_grab_focus(target);
	}
}

egfx_host_t *
egfx_host_create (egfx_surface_t *surf)
{
	lx_ensure_libs();
	bool wl = lx_is_wayland();
	if (!surf)
		return NULL;
	if (surf->native_container) {
		if (!egfx_host_native_container_available())
			return NULL;
		egfx_host_t *h = calloc(1, sizeof *h);
		if (!h)
			return NULL;
		h->surf = surf;
		h->wayland = wl;
		h->native_container = true;
		h->gtk_scale = 1;
		surf->host = h;
		atomic_init(&h->destroyed, 0);
		atomic_init(&h->visible, 0);
		atomic_init(&h->dirty, 0);
		pthread_mutex_init(&h->mu, NULL);
		pthread_cond_init(&h->cv, NULL);
		pthread_cond_init(&h->done_cv, NULL);

		h->gtk_win = lx_find_gtk_win(NULL, 0, 0);
		h->gtk_box = g_lx.gtk_box_new(1 /* GTK_ORIENTATION_VERTICAL */, 0);
		if (!h->gtk_win || !h->gtk_box) {
			surf->host = NULL;
			egfx_host_destroy(h);
			return NULL;
		}
		g_lx.g_object_ref_sink(h->gtk_box);

		memset(&surf->gpu_desc, 0, sizeof surf->gpu_desc);
		surf->gpu_desc.api = EGFX_GPU_NONE;
		surf->gpu_ready = true;
		if (surf->vtable && surf->vtable->create) {
			surf->provider_user = surf->vtable->create(
				surf, egfx_get_host_api(), &surf->gpu_desc, surf->init_args);
			if (!surf->provider_user) {
				surf->host = NULL;
				egfx_host_destroy(h);
				return NULL;
			}
		}
		return h;
	}
	if (!egfx_host_platform_available())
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

	if (h->native_container) {
		if (!h->gtk_box)
			return false;
		if (!vis) {
			atomic_store_explicit(&h->visible, 0, memory_order_release);
			lx_gtk_restore_emacs_focus(h);
			g_lx.gtk_widget_hide(h->gtk_box);
			return true;
		}
		void *gw = lx_find_gtk_win(title_hint, content_w, content_h);
		void *fixed = gw ? lx_find_gtk_fixed(gw) : NULL;
		if (!gw || !fixed)
			return false;
		void *gs = lx_gtk_get_surface(gw);
		int sc = gs ? lx_gtk_surface_get_scale(gs) : 1;
		if (sc < 1) sc = 1;
		int gx = (int) llround(vx1);
		int gy = (int) llround(vy1);
		int gwidth = (int) llround(vw);
		int gheight = (int) llround(vh);
		if (gwidth < 1) gwidth = 1;
		if (gheight < 1) gheight = 1;

		void *cur_parent = g_lx.gtk_widget_get_parent
			? g_lx.gtk_widget_get_parent(h->gtk_box) : NULL;
		if (cur_parent != fixed) {
			if (cur_parent && g_lx.gtk_container_remove)
				g_lx.gtk_container_remove(cur_parent, h->gtk_box);
			g_lx.gtk_fixed_put(fixed, h->gtk_box, gx, gy);
		} else if (gx != h->gtk_x || gy != h->gtk_y) {
			g_lx.gtk_fixed_move(fixed, h->gtk_box, gx, gy);
		}
		bool size_changed = (gwidth != h->gtk_w || gheight != h->gtk_h || sc != h->gtk_scale);
		if (size_changed || cur_parent != fixed)
			g_lx.gtk_widget_set_size_request(h->gtk_box, gwidth, gheight);

		h->gtk_win = gw;
		h->gtk_parent_fixed = fixed;
		h->gtk_x = gx;
		h->gtk_y = gy;
		h->gtk_w = gwidth;
		h->gtk_h = gheight;
		h->gtk_scale = sc;
		atomic_store_explicit(&h->visible, 1, memory_order_release);
		g_lx.gtk_widget_show(h->gtk_box);

		if (h->surf && (size_changed || cur_parent != fixed)) {
			int pw = gwidth * sc;
			int ph = gheight * sc;
			egfx_mutex_lock(&h->surf->mu);
			h->surf->phys_w = pw;
			h->surf->phys_h = ph;
			h->surf->scale = (double) sc;
			egfx_mutex_unlock(&h->surf->mu);
			egfx_core_resize_surface(h->surf, pw, ph, (double) sc);
		}
		return true;
	}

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
	if (!h || h->native_container
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	pthread_mutex_lock(&h->mu);
	pthread_cond_signal(&h->cv);
	pthread_mutex_unlock(&h->mu);
}

bool
egfx_host_run_on_gpu (egfx_host_t *h, bool (*fn)(void *ctx), void *ctx)
{
	if (!h || !fn || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	if (h->native_container)
		return fn(ctx);
	if (!h->thread_started)
		return false;
	pthread_mutex_lock(&h->mu);
	h->gpu_op_fn = fn;
	h->gpu_op_ctx = ctx;
	h->gpu_op_done = false;
	h->gpu_op_ok = false;
	h->gpu_op_pending = true;
	pthread_cond_signal(&h->cv);
	struct timespec until;
	clock_gettime(CLOCK_REALTIME, &until);
	until.tv_sec += 3;
	while (!h->gpu_op_done && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		if (pthread_cond_timedwait(&h->done_cv, &h->mu, &until) == ETIMEDOUT)
			break;
	}
	bool ok = h->gpu_op_done && h->gpu_op_ok;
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
	until.tv_sec += 3;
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
	if (h->native_container) {
		out->platform = EGFX_PLATFORM_GTK;
		out->handle.gtk.gtk_widget = h->gtk_box;
		out->handle.gtk.gtk_window = h->gtk_win;
	} else if (h->wayland) {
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
	if (h->native_container) {
		lx_gtk_restore_emacs_focus(h);
		if (h->surf && h->surf->vtable && h->surf->vtable->destroy
		    && h->surf->provider_user) {
			h->surf->vtable->destroy(h->surf->provider_user);
			h->surf->provider_user = NULL;
		}
		if (h->gtk_box) {
			void *par = g_lx.gtk_widget_get_parent
				? g_lx.gtk_widget_get_parent(h->gtk_box) : NULL;
			if (par && g_lx.gtk_container_remove)
				g_lx.gtk_container_remove(par, h->gtk_box);
			if (g_lx.gtk_widget_destroy)
				g_lx.gtk_widget_destroy(h->gtk_box);
			if (g_lx.g_object_unref)
				g_lx.g_object_unref(h->gtk_box);
			h->gtk_box = NULL;
		}
		h->gtk_parent_fixed = NULL;
		h->gtk_win = NULL;
	}
	pthread_mutex_lock(&h->mu);
	pthread_cond_broadcast(&h->cv);
	pthread_cond_broadcast(&h->done_cv);
	pthread_mutex_unlock(&h->mu);
	if (h->thread_started) {
		pthread_join(h->thread, NULL);
		h->thread_started = false;
	}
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
