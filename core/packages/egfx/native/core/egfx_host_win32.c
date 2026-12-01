/* egfx_host_win32.c --- Native Windows GPU compositor host for egfx  -*- c-file-style: "linux" -*-

   Embeds a child HWND backed by an OpenGL 3.3 Core (3.2 Core fallback) WGL
   context chosen via `wglChoosePixelFormatARB' on a dedicated render thread
   directly inside any Emacs frame window:
   - SetWindowRgn + CombineRgn for partial scrolling, rounded corners, and
     occlusion hole-punching
   - Three-mode input routing (WM_NCHITTEST HTTRANSPARENT vs HTCLIENT)
   - Zero Emacs message-loop stalls and synchronous FBO memory snapshots

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#include "egfx_internal.h"

#include <GL/gl.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define EGFX_WIN32_CLASS L"EgfxNativeSurface"
#define EGFX_WGL_MAJOR_ARB               0x2091
#define EGFX_WGL_MINOR_ARB               0x2092
#define EGFX_WGL_PROFILE_MASK_ARB        0x9126
#define EGFX_WGL_CORE_BIT_ARB            0x00000001
#define EGFX_WGL_DRAW_TO_WINDOW_ARB      0x2001
#define EGFX_WGL_ACCELERATION_ARB        0x2003
#define EGFX_WGL_SUPPORT_OPENGL_ARB      0x2010
#define EGFX_WGL_DOUBLE_BUFFER_ARB       0x2011
#define EGFX_WGL_PIXEL_TYPE_ARB          0x2013
#define EGFX_WGL_COLOR_BITS_ARB          0x2014
#define EGFX_WGL_ALPHA_BITS_ARB          0x201B
#define EGFX_WGL_FULL_ACCELERATION_ARB   0x2027
#define EGFX_WGL_TYPE_RGBA_ARB           0x202B

typedef BOOL  (WINAPI *pfn_wglChoosePixelFormatARB)(HDC, const int *, const FLOAT *, UINT, int *, UINT *);
typedef HGLRC (WINAPI *pfn_wglCreateContextAttribsARB)(HDC, HGLRC, const int *);
typedef BOOL  (WINAPI *pfn_wglSwapIntervalEXT)(int);
typedef UINT  (WINAPI *pfn_GetDpiForWindow)(HWND);
typedef struct { int cxLeftWidth, cxRightWidth, cyTopHeight, cyBottomHeight; } egfx_dwm_margins_t;
typedef HRESULT (WINAPI *pfn_DwmExtendFrameIntoClientArea)(HWND, const egfx_dwm_margins_t *);
static HMODULE g_dwmapi;
static pfn_DwmExtendFrameIntoClientArea g_dwm_extend;
static bool g_dwm_probed;
static pfn_wglChoosePixelFormatARB g_wgl_choose_pf_arb;
static pfn_wglCreateContextAttribsARB g_wgl_create_ctx_arb;
static pfn_wglSwapIntervalEXT g_wgl_swap_interval;
static pfn_GetDpiForWindow g_get_dpi_for_window;

static void
egfx_win32_probe_dwm (void)
{
	if (g_dwm_probed) return;
	g_dwm_probed = true;
	g_dwmapi = LoadLibraryA("dwmapi.dll");
	if (g_dwmapi)
		g_dwm_extend = (pfn_DwmExtendFrameIntoClientArea) (void *)
			GetProcAddress(g_dwmapi, "DwmExtendFrameIntoClientArea");
}

struct egfx_host {
	egfx_surface_t *surf;
	HWND hwnd;
	HWND parent_hwnd;
	HDC hdc;
	HGLRC hglrc;
	HANDLE thread;
	HANDLE init_done;
	HANDLE wake_ev;
	HANDLE op_done;
	CRITICAL_SECTION mu;

	bool init_ok;
	atomic_int destroyed;
	atomic_int visible;
	atomic_int dirty;
	atomic_int cursor_kind;

	int draw_w, draw_h;
	double scale;
	egfx_pointer_mode_t pointer_mode;
	egfx_keyboard_mode_t keyboard_mode;
	egfx_pacing_t pacing;
	double max_fps;

	bool gl_op_pending, gl_op_ok;
	bool (*gl_op_fn)(void *);
	void *gl_op_ctx;
	bool grab_pending, grab_ok;
	int grab_w, grab_h;
	uint8_t *grab_dst;
};

static HMODULE g_opengl32;
static INIT_ONCE g_class_once = INIT_ONCE_STATIC_INIT;

static void *
egfx_wgl_proc (void *ctx, const char *name)
{
	(void) ctx;
	if (!name) return NULL;
	void *p = (void *) wglGetProcAddress(name);
	uintptr_t a = (uintptr_t) p;
	if (a == 0 || a == 1 || a == 2 || a == 3 || a == (uintptr_t) -1) {
		if (!g_opengl32) g_opengl32 = GetModuleHandleA("opengl32.dll");
		if (!g_opengl32) g_opengl32 = LoadLibraryA("opengl32.dll");
		p = g_opengl32 ? (void *) GetProcAddress(g_opengl32, name) : NULL;
	}
	return p;
}

static uint32_t
win32_mods (void)
{
	uint32_t m = 0;
	if (GetKeyState(VK_SHIFT) < 0)   m |= EGFX_MOD_SHIFT;
	if (GetKeyState(VK_CONTROL) < 0) m |= EGFX_MOD_CTRL;
	if (GetKeyState(VK_MENU) < 0)    m |= EGFX_MOD_ALT;
	return m;
}

static LRESULT CALLBACK
egfx_win32_wndproc (HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
	egfx_host_t *h = (egfx_host_t *) GetWindowLongPtrW(hwnd, GWLP_USERDATA);
	switch (msg) {
	case WM_NCHITTEST:
		if (!h || h->pointer_mode == EGFX_POINTER_PASS_THROUGH)
			return HTTRANSPARENT;
		return HTCLIENT;
	case WM_MOUSEACTIVATE:
		if (!h || h->keyboard_mode != EGFX_KEYBOARD_RAW)
			return MA_NOACTIVATE;
		return MA_ACTIVATE;
	case WM_SETCURSOR:
		if (h && LOWORD(lp) == HTCLIENT) {
			LPCSTR idc = IDC_ARROW;
			switch (atomic_load_explicit(&h->cursor_kind, memory_order_acquire)) {
			case 1: idc = IDC_HAND;    break;
			case 2: idc = IDC_IBEAM;   break;
			case 3: idc = IDC_SIZEWE;  break;
			case 4: idc = IDC_SIZENS;  break;
			case 5: idc = IDC_SIZEALL; break;
			default: idc = IDC_ARROW;  break;
			}
			SetCursor(LoadCursorA(NULL, idc));
			return TRUE;
		}
		break;
	case WM_ERASEBKGND:
		return 1;
	case WM_PAINT: {
		PAINTSTRUCT ps;
		BeginPaint(hwnd, &ps);
		EndPaint(hwnd, &ps);
		if (h && !atomic_load_explicit(&h->destroyed, memory_order_acquire))
			egfx_host_request_redraw(h);
		return 0;
	}
	case WM_MOUSEMOVE:
	case WM_LBUTTONDOWN:
	case WM_LBUTTONUP:
	case WM_MBUTTONDOWN:
	case WM_MBUTTONUP:
	case WM_RBUTTONDOWN:
	case WM_RBUTTONUP:
		if (h && h->surf && h->pointer_mode != EGFX_POINTER_PASS_THROUGH) {
			egfx_input_event_t ev;
			memset(&ev, 0, sizeof ev);
			double sc = h->scale > 0.0 ? h->scale : 1.0;
			ev.x = (double) ((short) LOWORD(lp)) / sc;
			ev.y = (double) ((short) HIWORD(lp)) / sc;
			ev.modifiers = win32_mods();
			if (msg == WM_MOUSEMOVE) {
				ev.type = EGFX_EV_POINTER_MOVE;
			} else if (msg == WM_LBUTTONDOWN || msg == WM_MBUTTONDOWN || msg == WM_RBUTTONDOWN) {
				ev.type = EGFX_EV_POINTER_DOWN;
				ev.code = (msg == WM_LBUTTONDOWN) ? 1u : (msg == WM_MBUTTONDOWN) ? 2u : 3u;
				ev.clicks = 1u;
				if (h->keyboard_mode == EGFX_KEYBOARD_RAW)
					SetFocus(hwnd);
			} else {
				ev.type = EGFX_EV_POINTER_UP;
				ev.code = (msg == WM_LBUTTONUP) ? 1u : (msg == WM_MBUTTONUP) ? 2u : 3u;
			}
			egfx_surface_push_event(h->surf, &ev);
			return 0;
		}
		break;
	case WM_MOUSEWHEEL:
	case 0x020E: /* WM_MOUSEHWHEEL */
		if (h && h->surf && h->pointer_mode != EGFX_POINTER_PASS_THROUGH) {
			egfx_input_event_t ev;
			memset(&ev, 0, sizeof ev);
			ev.type = EGFX_EV_WHEEL;
			if (msg == WM_MOUSEWHEEL)
				ev.dy = (double) GET_WHEEL_DELTA_WPARAM(wp) / 120.0;
			else
				ev.dx = (double) GET_WHEEL_DELTA_WPARAM(wp) / 120.0;
			ev.modifiers = win32_mods();
			egfx_surface_push_event(h->surf, &ev);
			return 0;
		}
		break;
	case WM_KEYDOWN:
	case WM_KEYUP:
		if (h && h->surf && h->keyboard_mode == EGFX_KEYBOARD_RAW) {
			egfx_input_event_t ev;
			memset(&ev, 0, sizeof ev);
			ev.type = (msg == WM_KEYDOWN) ? EGFX_EV_KEY_DOWN : EGFX_EV_KEY_UP;
			ev.code = (uint32_t) ((lp >> 16) & 0xFFu);
			ev.modifiers = win32_mods();
			egfx_surface_push_event(h->surf, &ev);
			if (msg == WM_KEYDOWN && wp == VK_ESCAPE && ev.modifiers == 0 && h->parent_hwnd)
				SetFocus(h->parent_hwnd);
			return 0;
		}
		break;
	default:
		break;
	}
	return DefWindowProcW(hwnd, msg, wp, lp);
}

static void
egfx_win32_probe_wgl_arb (HINSTANCE hinst)
{
	HWND dummy = CreateWindowExW(
		0, EGFX_WIN32_CLASS, L"", WS_POPUP,
		0, 0, 1, 1, NULL, NULL, hinst, NULL);
	if (!dummy)
		return;
	HDC dc = GetDC(dummy);
	if (dc) {
		PIXELFORMATDESCRIPTOR pfd;
		memset(&pfd, 0, sizeof pfd);
		pfd.nSize = sizeof pfd;
		pfd.nVersion = 1;
		pfd.dwFlags = PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER;
		pfd.iPixelType = PFD_TYPE_RGBA;
		pfd.cColorBits = 24;
		pfd.cAlphaBits = 8;
		int pf = ChoosePixelFormat(dc, &pfd);
		if (pf && SetPixelFormat(dc, pf, &pfd)) {
			HGLRC prev_rc = wglGetCurrentContext();
			HDC prev_dc = wglGetCurrentDC();
			HGLRC rc = wglCreateContext(dc);
			if (rc && wglMakeCurrent(dc, rc)) {
				g_wgl_choose_pf_arb = (pfn_wglChoosePixelFormatARB) (void *)
					wglGetProcAddress("wglChoosePixelFormatARB");
				g_wgl_create_ctx_arb = (pfn_wglCreateContextAttribsARB) (void *)
					wglGetProcAddress("wglCreateContextAttribsARB");
				g_wgl_swap_interval = (pfn_wglSwapIntervalEXT) (void *)
					wglGetProcAddress("wglSwapIntervalEXT");
				wglMakeCurrent(prev_dc, prev_rc);
			}
			if (rc)
				wglDeleteContext(rc);
		}
		ReleaseDC(dummy, dc);
	}
	DestroyWindow(dummy);
}

static BOOL CALLBACK
egfx_win32_reg_cb (PINIT_ONCE once, PVOID p, PVOID *ctx)
{
	(void) once; (void) p; (void) ctx;
	HINSTANCE hinst = GetModuleHandleW(NULL);
	WNDCLASSEXW wc;
	memset(&wc, 0, sizeof wc);
	wc.cbSize = sizeof wc;
	wc.style = CS_OWNDC | CS_HREDRAW | CS_VREDRAW;
	wc.lpfnWndProc = egfx_win32_wndproc;
	wc.hInstance = hinst;
	wc.lpszClassName = EGFX_WIN32_CLASS;
	RegisterClassExW(&wc);

	HMODULE u32 = GetModuleHandleA("user32.dll");
	if (u32)
		g_get_dpi_for_window = (pfn_GetDpiForWindow) (void *)
			GetProcAddress(u32, "GetDpiForWindow");

	egfx_win32_probe_wgl_arb(hinst);
	return TRUE;
}

typedef struct {
	DWORD pid;
	const WCHAR *title;
	double cw, ch;
	bool any;
	HWND best;
	double best_score;
} w32_enum_t;

static BOOL CALLBACK
w32_enum_cb (HWND hwnd, LPARAM lp)
{
	w32_enum_t *ec = (w32_enum_t *) lp;
	DWORD pid = 0;
	GetWindowThreadProcessId(hwnd, &pid);
	if (pid != ec->pid || (!IsWindowVisible(hwnd) && !IsIconic(hwnd)))
		return TRUE;
	WCHAR cls[64];
	if (GetClassNameW(hwnd, cls, 64) > 0 && wcscmp(cls, EGFX_WIN32_CLASS) == 0)
		return TRUE;
	RECT cr;
	if (!GetClientRect(hwnd, &cr)) return TRUE;
	int w = cr.right - cr.left, h = cr.bottom - cr.top;
	if (w < 16 || h < 16) return TRUE;
	ec->any = true;
	double score = (ec->cw > 0 && ec->ch > 0)
		? (fabs((double) w - ec->cw) + fabs((double) h - ec->ch)) : 0.0;
	if (ec->title && ec->title[0]) {
		WCHAR buf[512];
		if (GetWindowTextW(hwnd, buf, 512) > 0 && wcscmp(buf, ec->title) == 0)
			score -= 1000.0;
	}
	if (score < ec->best_score) { ec->best_score = score; ec->best = hwnd; }
	return TRUE;
}

static HWND
w32_find_win (uint64_t wid, const char *title, double cw, double ch)
{
	if (wid != 0) {
		HWND h = (HWND) (uintptr_t) wid;
		if (IsWindow(h)) return h;
	}
	WCHAR wt[512] = { 0 };
	if (title && title[0])
		MultiByteToWideChar(CP_UTF8, 0, title, -1, wt, 511);
	w32_enum_t ec;
	memset(&ec, 0, sizeof ec);
	ec.pid = GetCurrentProcessId();
	ec.title = wt[0] ? wt : NULL;
	ec.cw = cw; ec.ch = ch; ec.best_score = 1e18;
	EnumWindows(w32_enum_cb, (LPARAM) &ec);
	return ec.best;
}

static HGLRC
w32_create_core_ctx (HDC hdc, pfn_wglCreateContextAttribsARB create_arb)
{
	if (!create_arb)
		return NULL;
	static const int attrs_33[] = {
		EGFX_WGL_MAJOR_ARB, 3, EGFX_WGL_MINOR_ARB, 3,
		EGFX_WGL_PROFILE_MASK_ARB, EGFX_WGL_CORE_BIT_ARB, 0
	};
	static const int attrs_32[] = {
		EGFX_WGL_MAJOR_ARB, 3, EGFX_WGL_MINOR_ARB, 2,
		EGFX_WGL_PROFILE_MASK_ARB, EGFX_WGL_CORE_BIT_ARB, 0
	};
	HGLRC core = create_arb(hdc, NULL, attrs_33);
	if (!core)
		core = create_arb(hdc, NULL, attrs_32);
	return core;
}

static DWORD WINAPI
w32_render_thread (LPVOID arg)
{
	egfx_host_t *h = (egfx_host_t *) arg;
	HGLRC rc = NULL;
	if (g_wgl_create_ctx_arb) {
		rc = w32_create_core_ctx(h->hdc, g_wgl_create_ctx_arb);
		if (rc && !wglMakeCurrent(h->hdc, rc)) {
			wglDeleteContext(rc);
			rc = NULL;
		}
	}
	if (!rc) {
		HGLRC tmp = wglCreateContext(h->hdc);
		if (!tmp || !wglMakeCurrent(h->hdc, tmp)) {
			if (tmp) wglDeleteContext(tmp);
			h->init_ok = false;
			SetEvent(h->init_done);
			return 1;
		}
		rc = tmp;
		pfn_wglCreateContextAttribsARB create_arb =
			(pfn_wglCreateContextAttribsARB) (void *) wglGetProcAddress("wglCreateContextAttribsARB");
		HGLRC core = w32_create_core_ctx(h->hdc, create_arb);
		if (core && wglMakeCurrent(h->hdc, core)) {
			wglDeleteContext(tmp);
			rc = core;
		} else if (core) {
			wglDeleteContext(core);
		}
	}
	h->hglrc = rc;
	pfn_wglSwapIntervalEXT si = g_wgl_swap_interval
		? g_wgl_swap_interval
		: (pfn_wglSwapIntervalEXT) (void *) wglGetProcAddress("wglSwapIntervalEXT");
	if (si) si(0);

	egfx_gpu_desc_t desc;
	memset(&desc, 0, sizeof desc);
	desc.api = EGFX_GPU_OPENGL;
	desc.gl_get_proc_address = egfx_wgl_proc;
	h->surf->gpu_desc = desc;
	h->surf->quad = egfx_quad_create(&desc);
	h->surf->gpu_ready = egfx_quad_is_ready(h->surf->quad);
	if (h->surf->gpu_ready && h->surf->vtable && h->surf->vtable->create) {
		h->surf->provider_user = h->surf->vtable->create(
			h->surf, egfx_get_host_api(), &desc, h->surf->init_args);
	}
	h->init_ok = h->surf->gpu_ready
		&& (!h->surf->vtable || !h->surf->vtable->create || h->surf->provider_user != NULL);
	SetEvent(h->init_done);
	if (!h->init_ok) goto cleanup;

	int prev_dw = 0, prev_dh = 0;
	for (;;) {
		bool vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		bool vsync = vis && h->pacing == EGFX_PACING_VSYNC;
		DWORD wait_ms = vsync ? (DWORD) fmax(4.0, 1000.0 / (h->max_fps > 0 ? h->max_fps : 60.0)) : 100;
		WaitForSingleObject(h->wake_ev, wait_ms);
		if (atomic_load_explicit(&h->destroyed, memory_order_acquire))
			break;

		EnterCriticalSection(&h->mu);
		bool do_op = h->gl_op_pending; h->gl_op_pending = false;
		bool (*op_fn)(void *) = h->gl_op_fn; void *op_ctx = h->gl_op_ctx;
		bool do_grab = h->grab_pending; h->grab_pending = false;
		int gw = h->grab_w, gh = h->grab_h; uint8_t *gdst = h->grab_dst;
		int dw = h->draw_w, dh = h->draw_h; double sc = h->scale > 0 ? h->scale : 1.0;
		LeaveCriticalSection(&h->mu);

		if (do_op && op_fn) {
			bool ok = op_fn(op_ctx);
			EnterCriticalSection(&h->mu); h->gl_op_ok = ok; LeaveCriticalSection(&h->mu);
			SetEvent(h->op_done);
		}
		if (do_grab) {
			bool ok = egfx_core_grab_rgba(h->surf, gw, gh, gdst);
			EnterCriticalSection(&h->mu); h->grab_ok = ok; LeaveCriticalSection(&h->mu);
			SetEvent(h->op_done);
		}
		if ((dw != prev_dw || dh != prev_dh) && dw > 0 && dh > 0) {
			prev_dw = dw; prev_dh = dh;
			if (h->surf->vtable && h->surf->vtable->resize && h->surf->provider_user)
				h->surf->vtable->resize(h->surf->provider_user, dw, dh, sc);
		}
		bool was_dirty = atomic_exchange_explicit(&h->dirty, 0, memory_order_acq_rel) != 0;
		vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		if (vis && dw > 0 && dh > 0 && (was_dirty || (vsync && egfx_core_needs_redraw(h->surf)))) {
			egfx_mutex_lock(&h->surf->mu);
			h->surf->phys_w = dw; h->surf->phys_h = dh; h->surf->scale = sc;
			egfx_mutex_unlock(&h->surf->mu);
			if (egfx_core_render_surface(h->surf, 0, dw, dh)) {
				SwapBuffers(h->hdc);
				atomic_fetch_add_explicit(&h->surf->frames, 1, memory_order_relaxed);
			}
		} else if (!vis && was_dirty && h->surf->vtable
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
	wglMakeCurrent(NULL, NULL);
	if (h->hglrc) wglDeleteContext(h->hglrc);
	return 0;
}

void
egfx_host_get_caps (egfx_platform_caps_t *out)
{
	if (!out) return;
	egfx_win32_probe_dwm();
	out->platform = EGFX_PLATFORM_WIN32;
	out->platform_name = "windows-nt";
	out->display_name = "w32";
	out->gpu_api_name = "wgl-opengl";
	out->supports_transparent = (g_dwm_extend != NULL);
	out->supports_region_mask = true;
	out->supports_gestures = false;
	out->supports_capture_keys = true;
}

bool
egfx_host_platform_available (void)
{
	w32_enum_t ec;
	memset(&ec, 0, sizeof ec);
	ec.pid = GetCurrentProcessId();
	ec.best_score = 1e18;
	EnumWindows(w32_enum_cb, (LPARAM) &ec);
	return ec.any;
}

egfx_host_t *
egfx_host_create (egfx_surface_t *surf)
{
	HWND owner = w32_find_win(0, NULL, 0, 0);
	if (!owner) return NULL;
	InitOnceExecuteOnce(&g_class_once, egfx_win32_reg_cb, NULL, NULL);

	egfx_host_t *h = calloc(1, sizeof *h);
	if (!h) return NULL;
	h->surf = surf;
	h->parent_hwnd = owner;
	h->scale = 1.0;
	InitializeCriticalSection(&h->mu);
	atomic_init(&h->destroyed, 0);
	atomic_init(&h->visible, 0);
	atomic_init(&h->dirty, 0);
	atomic_init(&h->cursor_kind, 0);
	h->init_done = CreateEventW(NULL, TRUE, FALSE, NULL);
	h->wake_ev = CreateEventW(NULL, FALSE, FALSE, NULL);
	h->op_done = CreateEventW(NULL, FALSE, FALSE, NULL);

	h->hwnd = CreateWindowExW(
		WS_EX_NOACTIVATE | WS_EX_NOPARENTNOTIFY,
		EGFX_WIN32_CLASS, L"", WS_CHILD | WS_CLIPSIBLINGS,
		0, 0, 1, 1, owner, NULL, GetModuleHandleW(NULL), NULL);
	if (!h->hwnd) goto fail;
	SetWindowLongPtrW(h->hwnd, GWLP_USERDATA, (LONG_PTR) h);
	h->hdc = GetDC(h->hwnd);
	if (!h->hdc) goto fail;

	PIXELFORMATDESCRIPTOR pfd;
	memset(&pfd, 0, sizeof pfd);
	int pf = 0;
	if (g_wgl_choose_pf_arb) {
		static const int iattrs[] = {
			EGFX_WGL_DRAW_TO_WINDOW_ARB, 1,
			EGFX_WGL_SUPPORT_OPENGL_ARB, 1,
			EGFX_WGL_DOUBLE_BUFFER_ARB, 1,
			EGFX_WGL_ACCELERATION_ARB, EGFX_WGL_FULL_ACCELERATION_ARB,
			EGFX_WGL_PIXEL_TYPE_ARB, EGFX_WGL_TYPE_RGBA_ARB,
			EGFX_WGL_COLOR_BITS_ARB, 32,
			EGFX_WGL_ALPHA_BITS_ARB, 8,
			0
		};
		UINT nfmt = 0;
		if (g_wgl_choose_pf_arb(h->hdc, iattrs, NULL, 1, &pf, &nfmt) && nfmt > 0 && pf > 0)
			DescribePixelFormat(h->hdc, pf, sizeof pfd, &pfd);
		else
			pf = 0;
	}
	if (!pf) {
		pfd.nSize = sizeof pfd; pfd.nVersion = 1;
		pfd.dwFlags = PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER;
		pfd.iPixelType = PFD_TYPE_RGBA; pfd.cColorBits = 24; pfd.cAlphaBits = 8;
		pf = ChoosePixelFormat(h->hdc, &pfd);
	}
	if (!pf || !SetPixelFormat(h->hdc, pf, &pfd)) goto fail;

	h->thread = CreateThread(NULL, 0, w32_render_thread, h, 0, NULL);
	if (!h->thread) goto fail;
	WaitForSingleObject(h->init_done, 5000);
	if (!h->init_ok) goto fail;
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
	if (!h || !h->hwnd || !cfg || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;

	h->pointer_mode = cfg->pointer_mode;
	h->keyboard_mode = cfg->keyboard_mode;
	h->pacing = cfg->pacing;
	h->max_fps = cfg->max_fps;

	double x = cfg->x, y = cfg->y, w = cfg->w, hh = cfg->h;
	double cx = (cfg->clip_w > 0 && cfg->clip_h > 0) ? cfg->clip_x : x;
	double cy = (cfg->clip_w > 0 && cfg->clip_h > 0) ? cfg->clip_y : y;
	double cw = (cfg->clip_w > 0 && cfg->clip_h > 0) ? cfg->clip_w : w;
	double ch = (cfg->clip_w > 0 && cfg->clip_h > 0) ? cfg->clip_h : hh;
	double vx1 = fmax(x, cx), vy1 = fmax(y, cy);
	double vx2 = fmin(x + w, cx + cw), vy2 = fmin(y + hh, cy + ch);
	bool vis = cfg->visible && (vx2 - vx1) >= 1.0 && (vy2 - vy1) >= 1.0;

	if (!vis) {
		atomic_store_explicit(&h->visible, 0, memory_order_release);
		if (IsWindowVisible(h->hwnd)) ShowWindow(h->hwnd, SW_HIDE);
		SetEvent(h->wake_ev);
		return true;
	}

	HWND parent = w32_find_win(window_id, title_hint, content_w, content_h);
	if (!parent) return false;
	LONG_PTR ps = GetWindowLongPtrW(parent, GWL_STYLE);
	if (!(ps & WS_CLIPCHILDREN))
		SetWindowLongPtrW(parent, GWL_STYLE, ps | WS_CLIPCHILDREN);
	if (parent != h->parent_hwnd) { SetParent(h->hwnd, parent); h->parent_hwnd = parent; }

	RECT cr; double sx = 1.0, sy = 1.0;
	double dpi_scale = 0.0;
	if (g_get_dpi_for_window) {
		UINT dpi = g_get_dpi_for_window(parent);
		if (dpi >= 96u)
			dpi_scale = (double) dpi / 96.0;
	}
	if (GetClientRect(parent, &cr) && content_w > 16.0 && content_h > 16.0) {
		double rx = (double) (cr.right - cr.left) / content_w;
		double ry = (double) (cr.bottom - cr.top) / content_h;
		if (fabs(rx - 1.0) >= 0.08 && rx >= 0.5 && rx <= 4.0) sx = rx;
		if (fabs(ry - 1.0) >= 0.08 && ry >= 0.5 && ry <= 4.0) sy = ry;
		/* Snap minor integer-rounding drift to the exact Per-Monitor DPI scale. */
		if (dpi_scale > 1.05) {
			if (fabs(sx - dpi_scale) < 0.05) sx = dpi_scale;
			if (fabs(sy - dpi_scale) < 0.05) sy = dpi_scale;
		}
	}
	int px = (int) llround(x * sx), py = (int) llround(y * sy);
	int pw = (int) llround(w * sx), ph = (int) llround(hh * sy);
	EnterCriticalSection(&h->mu);
	h->draw_w = pw; h->draw_h = ph; h->scale = sx;
	LeaveCriticalSection(&h->mu);

	atomic_store_explicit(&h->visible, 1, memory_order_release);
	egfx_win32_probe_dwm();
	if (g_dwm_extend) {
		egfx_dwm_margins_t m = cfg->transparent
			? (egfx_dwm_margins_t) { -1, -1, -1, -1 }
			: (egfx_dwm_margins_t) { 0, 0, 0, 0 };
		g_dwm_extend(h->hwnd, &m);
	}
	SetWindowPos(h->hwnd, HWND_TOP, px, py, pw, ph,
	             SWP_NOACTIVATE | SWP_SHOWWINDOW | SWP_NOCOPYBITS);

	/* Clipping + rounded corners + occlusion hole-punching via Win32 HRGN. */
	int rx1 = (int) llround((vx1 - x) * sx), ry1 = (int) llround((vy1 - y) * sy);
	int rx2 = (int) llround((vx2 - x) * sx), ry2 = (int) llround((vy2 - y) * sy);
	int rad = (int) llround(cfg->corner_radius * sx * 2.0);
	HRGN rgn = (rad > 1)
		? CreateRoundRectRgn(rx1, ry1, rx2 + 1, ry2 + 1, rad, rad)
		: CreateRectRgn(rx1, ry1, rx2, ry2);
	if (rgn) {
		for (int i = 0; i < cfg->hole_count; i++) {
			HRGN hr = CreateRectRgn(
				rx1 + (int) llround(cfg->holes[i].x * sx),
				ry1 + (int) llround(cfg->holes[i].y * sy),
				rx1 + (int) llround((cfg->holes[i].x + cfg->holes[i].w) * sx),
				ry1 + (int) llround((cfg->holes[i].y + cfg->holes[i].h) * sy));
			if (hr) { CombineRgn(rgn, rgn, hr, RGN_DIFF); DeleteObject(hr); }
		}
		SetWindowRgn(h->hwnd, rgn, TRUE);
	}

	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	SetEvent(h->wake_ev);
	return true;
}

void
egfx_host_request_redraw (egfx_host_t *h)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	SetEvent(h->wake_ev);
}

bool
egfx_host_run_on_gl (egfx_host_t *h, bool (*fn)(void *ctx), void *ctx)
{
	if (!h || !fn || !h->thread || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	EnterCriticalSection(&h->mu);
	h->gl_op_fn = fn; h->gl_op_ctx = ctx;
	h->gl_op_pending = true; h->gl_op_ok = false;
	LeaveCriticalSection(&h->mu);
	ResetEvent(h->op_done);
	SetEvent(h->wake_ev);
	if (WaitForSingleObject(h->op_done, 1500) != WAIT_OBJECT_0) return false;
	EnterCriticalSection(&h->mu);
	bool ok = h->gl_op_ok;
	LeaveCriticalSection(&h->mu);
	return ok;
}

bool
egfx_host_grab_rgba (egfx_host_t *h, int w, int h_px, uint8_t *dst_rgba)
{
	if (!h || !h->thread || !dst_rgba || w <= 0 || h_px <= 0
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	EnterCriticalSection(&h->mu);
	h->grab_w = w; h->grab_h = h_px; h->grab_dst = dst_rgba;
	h->grab_ok = false; h->grab_pending = true;
	LeaveCriticalSection(&h->mu);
	ResetEvent(h->op_done);
	SetEvent(h->wake_ev);
	if (WaitForSingleObject(h->op_done, 1500) != WAIT_OBJECT_0) return false;
	EnterCriticalSection(&h->mu);
	bool ok = h->grab_ok; h->grab_dst = NULL;
	LeaveCriticalSection(&h->mu);
	return ok;
}

bool
egfx_host_get_raw_handle (egfx_host_t *h, egfx_raw_window_handle_t *out)
{
	if (!h || !out || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	memset(out, 0, sizeof *out);
	out->platform = EGFX_PLATFORM_WIN32;
	out->handle.win32.hwnd = h->hwnd;
	out->handle.win32.hinstance = GetModuleHandleW(NULL);
	return true;
}

void
egfx_host_destroy (egfx_host_t *h)
{
	if (!h) return;
	if (atomic_exchange_explicit(&h->destroyed, 1, memory_order_acq_rel) != 0)
		return;
	atomic_store_explicit(&h->visible, 0, memory_order_release);
	if (h->wake_ev) SetEvent(h->wake_ev);
	if (h->thread) { WaitForSingleObject(h->thread, 3000); CloseHandle(h->thread); }
	if (h->hdc && h->hwnd) ReleaseDC(h->hwnd, h->hdc);
	if (h->hwnd) DestroyWindow(h->hwnd);
	if (h->init_done) CloseHandle(h->init_done);
	if (h->wake_ev)   CloseHandle(h->wake_ev);
	if (h->op_done)   CloseHandle(h->op_done);
	DeleteCriticalSection(&h->mu);
	free(h);
}

void
egfx_host_set_cursor (egfx_host_t *h, int cursor_kind)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	int prev = atomic_exchange_explicit(&h->cursor_kind, cursor_kind, memory_order_acq_rel);
	if (prev != cursor_kind && h->hwnd && IsWindowVisible(h->hwnd)) {
		POINT pt;
		if (GetCursorPos(&pt) && WindowFromPoint(pt) == h->hwnd)
			PostMessageW(h->hwnd, WM_SETCURSOR, (WPARAM) h->hwnd,
			             MAKELPARAM(HTCLIENT, WM_MOUSEMOVE));
	}
}
