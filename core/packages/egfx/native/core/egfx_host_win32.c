/* egfx_host_win32.c --- Native Windows Direct3D 11 + DirectComposition host  -*- c-file-style: "linux" -*-

   Embeds a child HWND backed by a Direct3D 11 Flip-Model swapchain attached to
   DirectComposition (zero WGL / OpenGL dependencies) on a dedicated render
   thread directly inside any Emacs frame window:
   - Hardware D3D11 device shared across surfaces (automatic WARP fallback)
   - DirectComposition premultiplied-alpha compositing (transparent + opaque)
   - SetWindowRgn + CombineRgn for partial scrolling, rounded corners, and
     occlusion hole-punching
   - Three-mode input routing (WM_NCHITTEST HTTRANSPARENT vs HTCLIENT)
   - Per-Monitor DPI snapping and synchronous D3D11 offscreen RGBA8 snapshots

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#define COBJMACROS
#include "egfx_internal.h"

#include <d3d11.h>
#include <dxgi1_2.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define EGFX_WIN32_CLASS L"EgfxNativeSurface"

/* Explicit COM IIDs (avoids link-time -ldxguid / -luuid dependencies). */
static const GUID EGFX_IID_IDXGIDevice = {
	0x54ec77fa, 0x1377, 0x44e6, { 0x8c, 0x32, 0x88, 0xfd, 0x5f, 0x44, 0xc8, 0x4c }
};
static const GUID EGFX_IID_IDXGIAdapter = {
	0x2411e7e1, 0x12ac, 0x4ccf, { 0xbd, 0x14, 0x97, 0x98, 0xe8, 0x53, 0x4d, 0xc0 }
};
static const GUID EGFX_IID_IDXGIFactory2 = {
	0x50c83a1c, 0xe072, 0x4c48, { 0x87, 0xb0, 0x36, 0x30, 0xfa, 0x36, 0xa6, 0xd0 }
};
static const GUID EGFX_IID_ID3D10Multithread = {
	0x9b7e4e00, 0x342c, 0x4106, { 0xa1, 0x9f, 0x4f, 0x27, 0x04, 0xf6, 0x89, 0xf0 }
};
static const GUID EGFX_IID_IDCompositionDevice = {
	0xc37ea93a, 0xe7aa, 0x450d, { 0xb1, 0x6f, 0x97, 0x46, 0xcb, 0x04, 0x07, 0xf3 }
};

/* Minimal pure-C COM vtable wrappers for ID3D10Multithread and DirectComposition
   (dcomp.h omits C COBJMACROS in MinGW and Windows SDK). */
typedef struct egfx_d3d10_mt_vtbl {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(void *);
	ULONG   (STDMETHODCALLTYPE *Release)(void *);
	void    (STDMETHODCALLTYPE *Enter)(void *);
	void    (STDMETHODCALLTYPE *Leave)(void *);
	BOOL    (STDMETHODCALLTYPE *SetMultithreadProtected)(void *, BOOL);
	BOOL    (STDMETHODCALLTYPE *GetMultithreadProtected)(void *);
} egfx_d3d10_mt_vtbl_t;

typedef struct {
	const egfx_d3d10_mt_vtbl_t *lpVtbl;
} egfx_d3d10_mt_t;

typedef struct egfx_dcomp_visual egfx_dcomp_visual_t;
typedef struct egfx_dcomp_target egfx_dcomp_target_t;
typedef struct egfx_dcomp_device egfx_dcomp_device_t;

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(egfx_dcomp_visual_t *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(egfx_dcomp_visual_t *);
	ULONG   (STDMETHODCALLTYPE *Release)(egfx_dcomp_visual_t *);
	void *slot03_SetOffsetX_a;
	void *slot04_SetOffsetX_b;
	void *slot05_SetOffsetY_a;
	void *slot06_SetOffsetY_b;
	void *slot07_SetTransform_a;
	void *slot08_SetTransform_b;
	void *slot09_SetTransformParent;
	void *slot10_SetEffect;
	void *slot11_SetBitmapInterpolationMode;
	void *slot12_SetBorderMode;
	void *slot13_SetClip_a;
	void *slot14_SetClip_b;
	HRESULT (STDMETHODCALLTYPE *SetContent)(egfx_dcomp_visual_t *, IUnknown *);
} egfx_dcomp_visual_vtbl_t;

struct egfx_dcomp_visual {
	const egfx_dcomp_visual_vtbl_t *lpVtbl;
};

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(egfx_dcomp_target_t *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(egfx_dcomp_target_t *);
	ULONG   (STDMETHODCALLTYPE *Release)(egfx_dcomp_target_t *);
	HRESULT (STDMETHODCALLTYPE *SetRoot)(egfx_dcomp_target_t *, egfx_dcomp_visual_t *);
} egfx_dcomp_target_vtbl_t;

struct egfx_dcomp_target {
	const egfx_dcomp_target_vtbl_t *lpVtbl;
};

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(egfx_dcomp_device_t *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(egfx_dcomp_device_t *);
	ULONG   (STDMETHODCALLTYPE *Release)(egfx_dcomp_device_t *);
	HRESULT (STDMETHODCALLTYPE *Commit)(egfx_dcomp_device_t *);
	HRESULT (STDMETHODCALLTYPE *WaitForCommitCompletion)(egfx_dcomp_device_t *);
	void *slot05_GetFrameStatistics;
	HRESULT (STDMETHODCALLTYPE *CreateTargetForHwnd)(egfx_dcomp_device_t *, HWND, BOOL, egfx_dcomp_target_t **);
	HRESULT (STDMETHODCALLTYPE *CreateVisual)(egfx_dcomp_device_t *, egfx_dcomp_visual_t **);
} egfx_dcomp_device_vtbl_t;

struct egfx_dcomp_device {
	const egfx_dcomp_device_vtbl_t *lpVtbl;
};

typedef HRESULT (WINAPI *pfn_DCompositionCreateDevice)(IDXGIDevice *, REFIID, void **);
typedef UINT    (WINAPI *pfn_GetDpiForWindow)(HWND);

/* Process-wide shared D3D11 + DXGI + DirectComposition singletons. */
static INIT_ONCE g_d3d_once = INIT_ONCE_STATIC_INIT;
static INIT_ONCE g_class_once = INIT_ONCE_STATIC_INIT;
static ID3D11Device *g_d3d_dev;
static ID3D11DeviceContext *g_d3d_ctx;
static IDXGIFactory2 *g_dxgi_factory;
static HMODULE g_dcomp_dll;
static egfx_dcomp_device_t *g_dcomp_dev;
static pfn_GetDpiForWindow g_get_dpi_for_window;

static BOOL CALLBACK
egfx_win32_d3d_init_cb (PINIT_ONCE once, PVOID p, PVOID *ctx)
{
	(void) once; (void) p; (void) ctx;
	static const D3D_FEATURE_LEVEL levels[] = {
		D3D_FEATURE_LEVEL_11_0,
		D3D_FEATURE_LEVEL_10_1,
		D3D_FEATURE_LEVEL_10_0
	};
	UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
	HRESULT hr = D3D11CreateDevice(
		NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, flags,
		levels, (UINT) (sizeof(levels) / sizeof(levels[0])),
		D3D11_SDK_VERSION, &g_d3d_dev, NULL, &g_d3d_ctx);
	if (FAILED(hr) || !g_d3d_dev || !g_d3d_ctx) {
		hr = D3D11CreateDevice(
			NULL, D3D_DRIVER_TYPE_WARP, NULL, flags,
			levels, (UINT) (sizeof(levels) / sizeof(levels[0])),
			D3D11_SDK_VERSION, &g_d3d_dev, NULL, &g_d3d_ctx);
	}
	if (FAILED(hr) || !g_d3d_dev || !g_d3d_ctx) {
		if (g_d3d_ctx) { ID3D11DeviceContext_Release(g_d3d_ctx); g_d3d_ctx = NULL; }
		if (g_d3d_dev) { ID3D11Device_Release(g_d3d_dev); g_d3d_dev = NULL; }
		return TRUE;
	}

	/* Enable D3D11 driver-level multithread protection for shared device use. */
	egfx_d3d10_mt_t *mt = NULL;
	if (SUCCEEDED(ID3D11Device_QueryInterface(g_d3d_dev, &EGFX_IID_ID3D10Multithread,
	                                          (void **) &mt)) && mt) {
		mt->lpVtbl->SetMultithreadProtected(mt, TRUE);
		mt->lpVtbl->Release(mt);
	}

	IDXGIDevice *dxgi_dev = NULL;
	if (SUCCEEDED(ID3D11Device_QueryInterface(g_d3d_dev, &EGFX_IID_IDXGIDevice,
	                                          (void **) &dxgi_dev)) && dxgi_dev) {
		IDXGIAdapter *adapter = NULL;
		if (SUCCEEDED(IDXGIDevice_GetParent(dxgi_dev, &EGFX_IID_IDXGIAdapter,
		                                    (void **) &adapter)) && adapter) {
			IDXGIAdapter_GetParent(adapter, &EGFX_IID_IDXGIFactory2,
			                       (void **) &g_dxgi_factory);
			IDXGIAdapter_Release(adapter);
		}
		g_dcomp_dll = LoadLibraryA("dcomp.dll");
		if (g_dcomp_dll) {
			pfn_DCompositionCreateDevice create_dcomp =
				(pfn_DCompositionCreateDevice) (void *)
				GetProcAddress(g_dcomp_dll, "DCompositionCreateDevice");
			if (create_dcomp) {
				create_dcomp(dxgi_dev, &EGFX_IID_IDCompositionDevice,
				             (void **) &g_dcomp_dev);
			}
		}
		IDXGIDevice_Release(dxgi_dev);
	}
	return TRUE;
}

static bool
egfx_win32_ensure_d3d11 (void)
{
	InitOnceExecuteOnce(&g_d3d_once, egfx_win32_d3d_init_cb, NULL, NULL);
	return g_d3d_dev != NULL && g_d3d_ctx != NULL && g_dxgi_factory != NULL;
}

struct egfx_host {
	egfx_surface_t *surf;
	bool native_container;
	HWND hwnd;
	HWND parent_hwnd;
	IDXGISwapChain1 *swapchain;
	egfx_dcomp_target_t *dcomp_target;
	egfx_dcomp_visual_t *dcomp_visual;
	bool using_dcomp;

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

	bool gpu_op_pending, gpu_op_ok;
	bool (*gpu_op_fn)(void *);
	void *gpu_op_ctx;
	bool grab_pending, grab_ok;
	int grab_w, grab_h;
	uint8_t *grab_dst;
};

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
		if (h && h->native_container)
			return HTCLIENT;
		if (!h || h->pointer_mode == EGFX_POINTER_PASS_THROUGH)
			return HTTRANSPARENT;
		return HTCLIENT;
	case WM_MOUSEACTIVATE:
		if (h && h->native_container)
			return MA_ACTIVATE;
		if (!h || h->keyboard_mode != EGFX_KEYBOARD_RAW)
			return MA_NOACTIVATE;
		return MA_ACTIVATE;
	case WM_SETCURSOR:
		if (h && h->native_container)
			break;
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
		if (h && !h->native_container
		    && !atomic_load_explicit(&h->destroyed, memory_order_acquire))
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
		if (h && !h->native_container && h->surf && h->pointer_mode != EGFX_POINTER_PASS_THROUGH) {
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
		if (h && !h->native_container && h->surf && h->pointer_mode != EGFX_POINTER_PASS_THROUGH) {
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
		if (h && !h->native_container && h->surf && h->keyboard_mode == EGFX_KEYBOARD_RAW) {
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

static BOOL CALLBACK
egfx_win32_reg_cb (PINIT_ONCE once, PVOID p, PVOID *ctx)
{
	(void) once; (void) p; (void) ctx;
	HINSTANCE hinst = GetModuleHandleW(NULL);
	WNDCLASSEXW wc;
	memset(&wc, 0, sizeof wc);
	wc.cbSize = sizeof wc;
	wc.style = CS_HREDRAW | CS_VREDRAW;
	wc.lpfnWndProc = egfx_win32_wndproc;
	wc.hInstance = hinst;
	wc.hbrBackground = NULL;
	wc.lpszClassName = EGFX_WIN32_CLASS;
	RegisterClassExW(&wc);

	HMODULE u32 = GetModuleHandleA("user32.dll");
	if (u32)
		g_get_dpi_for_window = (pfn_GetDpiForWindow) (void *)
			GetProcAddress(u32, "GetDpiForWindow");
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

static bool
w32_create_swapchain (egfx_host_t *h)
{
	if (!egfx_win32_ensure_d3d11())
		return false;

	/* Primary path: DirectComposition + DXGI Flip-Model premultiplied swapchain. */
	if (g_dcomp_dev) {
		static const DXGI_SWAP_EFFECT effects[] = {
			DXGI_SWAP_EFFECT_FLIP_DISCARD,
			DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL
		};
		for (int i = 0; i < 2 && !h->swapchain; i++) {
			DXGI_SWAP_CHAIN_DESC1 scd;
			memset(&scd, 0, sizeof scd);
			scd.Width = 2;
			scd.Height = 2;
			scd.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
			scd.SampleDesc.Count = 1;
			scd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
			scd.BufferCount = 2;
			scd.Scaling = DXGI_SCALING_STRETCH;
			scd.SwapEffect = effects[i];
			scd.AlphaMode = DXGI_ALPHA_MODE_PREMULTIPLIED;
			if (FAILED(IDXGIFactory2_CreateSwapChainForComposition(
				    g_dxgi_factory, (IUnknown *) g_d3d_dev,
				    &scd, NULL, &h->swapchain))) {
				h->swapchain = NULL;
			}
		}
		if (h->swapchain) {
			if (SUCCEEDED(g_dcomp_dev->lpVtbl->CreateTargetForHwnd(
				    g_dcomp_dev, h->hwnd, TRUE, &h->dcomp_target))
			    && h->dcomp_target
			    && SUCCEEDED(g_dcomp_dev->lpVtbl->CreateVisual(
				    g_dcomp_dev, &h->dcomp_visual))
			    && h->dcomp_visual
			    && SUCCEEDED(h->dcomp_visual->lpVtbl->SetContent(
				    h->dcomp_visual, (IUnknown *) h->swapchain))
			    && SUCCEEDED(h->dcomp_target->lpVtbl->SetRoot(
				    h->dcomp_target, h->dcomp_visual))
			    && SUCCEEDED(g_dcomp_dev->lpVtbl->Commit(g_dcomp_dev))) {
				h->using_dcomp = true;
				return true;
			}
			if (h->dcomp_visual) {
				h->dcomp_visual->lpVtbl->Release(h->dcomp_visual);
				h->dcomp_visual = NULL;
			}
			if (h->dcomp_target) {
				h->dcomp_target->lpVtbl->Release(h->dcomp_target);
				h->dcomp_target = NULL;
			}
			IDXGISwapChain1_Release(h->swapchain);
			h->swapchain = NULL;
		}
	}

	/* Fallback path: standard HWND Flip-Model (or Discard) swapchain. */
	static const DXGI_SWAP_EFFECT hwnd_effects[] = {
		DXGI_SWAP_EFFECT_FLIP_DISCARD,
		DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL,
		DXGI_SWAP_EFFECT_DISCARD
	};
	for (int i = 0; i < 3 && !h->swapchain; i++) {
		DXGI_SWAP_CHAIN_DESC1 scd;
		memset(&scd, 0, sizeof scd);
		scd.Width = 2;
		scd.Height = 2;
		scd.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
		scd.SampleDesc.Count = 1;
		scd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
		scd.BufferCount = (i < 2) ? 2 : 1;
		scd.Scaling = DXGI_SCALING_STRETCH;
		scd.SwapEffect = hwnd_effects[i];
		scd.AlphaMode = DXGI_ALPHA_MODE_UNSPECIFIED;
		if (FAILED(IDXGIFactory2_CreateSwapChainForHwnd(
			    g_dxgi_factory, (IUnknown *) g_d3d_dev, h->hwnd,
			    &scd, NULL, NULL, &h->swapchain))) {
			h->swapchain = NULL;
		}
	}
	h->using_dcomp = false;
	return h->swapchain != NULL;
}

static void
w32_release_swapchain (egfx_host_t *h)
{
	if (h->dcomp_target) {
		h->dcomp_target->lpVtbl->SetRoot(h->dcomp_target, NULL);
		if (g_dcomp_dev)
			g_dcomp_dev->lpVtbl->Commit(g_dcomp_dev);
		h->dcomp_target->lpVtbl->Release(h->dcomp_target);
		h->dcomp_target = NULL;
	}
	if (h->dcomp_visual) {
		h->dcomp_visual->lpVtbl->SetContent(h->dcomp_visual, NULL);
		h->dcomp_visual->lpVtbl->Release(h->dcomp_visual);
		h->dcomp_visual = NULL;
	}
	if (h->swapchain) {
		IDXGISwapChain1_Release(h->swapchain);
		h->swapchain = NULL;
	}
}

static DWORD WINAPI
w32_render_thread (LPVOID arg)
{
	egfx_host_t *h = (egfx_host_t *) arg;
	if (!w32_create_swapchain(h)) {
		h->init_ok = false;
		SetEvent(h->init_done);
		return 1;
	}

	egfx_gpu_desc_t desc;
	memset(&desc, 0, sizeof desc);
	desc.api = EGFX_GPU_D3D11;
	desc.d3d11_device = g_d3d_dev;
	desc.d3d11_context = g_d3d_ctx;
	desc.dxgi_swapchain = h->swapchain;
	desc.d3d11_composition = h->using_dcomp;
	h->surf->gpu_desc = desc;

	if (h->surf->vtable && h->surf->vtable->create) {
		h->surf->provider_user = h->surf->vtable->create(
			h->surf, egfx_get_host_api(), &desc, h->surf->init_args);
	}
	h->surf->gpu_ready = (!h->surf->vtable || !h->surf->vtable->create
	                      || h->surf->provider_user != NULL);
	h->init_ok = h->surf->gpu_ready;
	SetEvent(h->init_done);
	if (!h->init_ok)
		goto cleanup;

	int prev_dw = 0, prev_dh = 0;
	for (;;) {
		bool vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		bool vsync = vis && h->pacing == EGFX_PACING_VSYNC;
		DWORD wait_ms = vsync
			? (DWORD) fmax(4.0, 1000.0 / (h->max_fps > 0 ? h->max_fps : 60.0))
			: 100;
		WaitForSingleObject(h->wake_ev, wait_ms);
		if (atomic_load_explicit(&h->destroyed, memory_order_acquire))
			break;

		EnterCriticalSection(&h->mu);
		bool do_op = h->gpu_op_pending; h->gpu_op_pending = false;
		bool (*op_fn)(void *) = h->gpu_op_fn; void *op_ctx = h->gpu_op_ctx;
		bool do_grab = h->grab_pending; h->grab_pending = false;
		int gw = h->grab_w, gh = h->grab_h; uint8_t *gdst = h->grab_dst;
		int dw = h->draw_w, dh = h->draw_h; double sc = h->scale > 0 ? h->scale : 1.0;
		LeaveCriticalSection(&h->mu);

		if (do_op && op_fn) {
			bool ok = op_fn(op_ctx);
			EnterCriticalSection(&h->mu); h->gpu_op_ok = ok; LeaveCriticalSection(&h->mu);
			SetEvent(h->op_done);
		}
		if (do_grab) {
			bool ok = egfx_core_grab_rgba(h->surf, gw, gh, gdst);
			EnterCriticalSection(&h->mu); h->grab_ok = ok; LeaveCriticalSection(&h->mu);
			SetEvent(h->op_done);
		}
		if ((dw != prev_dw || dh != prev_dh) && dw > 0 && dh > 0) {
			prev_dw = dw; prev_dh = dh;
			egfx_core_resize_surface(h->surf, dw, dh, sc);
		}
		bool was_dirty = atomic_exchange_explicit(&h->dirty, 0, memory_order_acq_rel) != 0;
		vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		if (vis && dw > 0 && dh > 0
		    && (was_dirty || (vsync && egfx_core_needs_redraw(h->surf)))) {
			egfx_mutex_lock(&h->surf->mu);
			h->surf->phys_w = dw; h->surf->phys_h = dh; h->surf->scale = sc;
			egfx_mutex_unlock(&h->surf->mu);
			if (egfx_core_render_surface(h->surf, dw, dh))
				atomic_fetch_add_explicit(&h->surf->frames, 1, memory_order_relaxed);
		} else if (!vis && was_dirty && h->surf->vtable
		           && h->surf->vtable->render && h->surf->provider_user) {
			h->surf->vtable->render(h->surf->provider_user, 0, 0, false);
		}
	}

cleanup:
	if (h->surf) {
		if (h->surf->vtable && h->surf->vtable->destroy && h->surf->provider_user) {
			h->surf->vtable->destroy(h->surf->provider_user);
			h->surf->provider_user = NULL;
		}
		egfx_core_destroy_blitter(h->surf);
	}
	w32_release_swapchain(h);
	return 0;
}

void
egfx_host_get_caps (egfx_platform_caps_t *out)
{
	if (!out) return;
	egfx_win32_ensure_d3d11();
	out->platform = EGFX_PLATFORM_WIN32;
	out->platform_name = "windows-nt";
	out->display_name = "w32";
	out->gpu_api_name = "d3d11";
	out->supports_transparent = (g_dcomp_dev != NULL);
	out->supports_region_mask = true;
	out->supports_gestures = false;
	out->supports_capture_keys = true;
}

bool
egfx_host_platform_available (void)
{
	if (!egfx_win32_ensure_d3d11())
		return false;
	w32_enum_t ec;
	memset(&ec, 0, sizeof ec);
	ec.pid = GetCurrentProcessId();
	ec.best_score = 1e18;
	EnumWindows(w32_enum_cb, (LPARAM) &ec);
	return ec.any;
}

bool
egfx_host_native_container_available (void)
{
	w32_enum_t ec;
	memset(&ec, 0, sizeof ec);
	ec.pid = GetCurrentProcessId();
	ec.best_score = 1e18;
	EnumWindows(w32_enum_cb, (LPARAM) &ec);
	return ec.any;
}

static void
w32_restore_emacs_focus (egfx_host_t *h)
{
	if (!h || !h->hwnd || !h->parent_hwnd)
		return;
	HWND foc = GetFocus();
	if (foc && (foc == h->hwnd || IsChild(h->hwnd, foc)))
		SetFocus(h->parent_hwnd);
}

egfx_host_t *
egfx_host_create (egfx_surface_t *surf)
{
	if (!surf)
		return NULL;
	if (!surf->native_container && !egfx_win32_ensure_d3d11())
		return NULL;
	HWND owner = w32_find_win(0, NULL, 0, 0);
	if (!owner) return NULL;
	InitOnceExecuteOnce(&g_class_once, egfx_win32_reg_cb, NULL, NULL);

	egfx_host_t *h = calloc(1, sizeof *h);
	if (!h) return NULL;
	h->surf = surf;
	h->native_container = surf->native_container;
	h->parent_hwnd = owner;
	h->scale = 1.0;
	surf->host = h;
	InitializeCriticalSection(&h->mu);
	atomic_init(&h->destroyed, 0);
	atomic_init(&h->visible, 0);
	atomic_init(&h->dirty, 0);
	atomic_init(&h->cursor_kind, 0);

	DWORD ex_style = h->native_container ? 0u : (WS_EX_NOACTIVATE | WS_EX_NOPARENTNOTIFY);
	DWORD style = h->native_container
		? (WS_CHILD | WS_CLIPSIBLINGS | WS_CLIPCHILDREN)
		: (WS_CHILD | WS_CLIPSIBLINGS);
	h->hwnd = CreateWindowExW(
		ex_style, EGFX_WIN32_CLASS, L"", style,
		0, 0, 2, 2, owner, NULL, GetModuleHandleW(NULL), NULL);
	if (!h->hwnd) goto fail;
	SetWindowLongPtrW(h->hwnd, GWLP_USERDATA, (LONG_PTR) h);

	if (h->native_container) {
		memset(&surf->gpu_desc, 0, sizeof surf->gpu_desc);
		surf->gpu_desc.api = EGFX_GPU_NONE;
		surf->gpu_ready = true;
		if (surf->vtable && surf->vtable->create) {
			surf->provider_user = surf->vtable->create(
				surf, egfx_get_host_api(), &surf->gpu_desc, surf->init_args);
			if (!surf->provider_user)
				goto fail;
		}
		h->init_ok = true;
		return h;
	}

	h->init_done = CreateEventW(NULL, TRUE, FALSE, NULL);
	h->wake_ev = CreateEventW(NULL, FALSE, FALSE, NULL);
	h->op_done = CreateEventW(NULL, FALSE, FALSE, NULL);
	h->thread = CreateThread(NULL, 0, w32_render_thread, h, 0, NULL);
	if (!h->thread) goto fail;
	WaitForSingleObject(h->init_done, 5000);
	if (!h->init_ok) goto fail;
	return h;

fail:
	surf->host = NULL;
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
		if (h->native_container)
			w32_restore_emacs_focus(h);
		if (IsWindowVisible(h->hwnd)) ShowWindow(h->hwnd, SW_HIDE);
		if (h->wake_ev) SetEvent(h->wake_ev);
		return true;
	}

	HWND parent = w32_find_win(window_id, title_hint, content_w, content_h);
	if (!parent) return false;
	LONG_PTR ps = GetWindowLongPtrW(parent, GWL_STYLE);
	if (!(ps & WS_CLIPCHILDREN))
		SetWindowLongPtrW(parent, GWL_STYLE, ps | WS_CLIPCHILDREN);
	if (parent != h->parent_hwnd) {
		SetParent(h->hwnd, parent);
		h->parent_hwnd = parent;
	}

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

	if (h->native_container) {
		if (h->surf && pw > 0 && ph > 0) {
			egfx_mutex_lock(&h->surf->mu);
			h->surf->phys_w = pw;
			h->surf->phys_h = ph;
			h->surf->scale = sx;
			egfx_mutex_unlock(&h->surf->mu);
			egfx_core_resize_surface(h->surf, pw, ph, sx);
		}
		return true;
	}

	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	if (h->wake_ev) SetEvent(h->wake_ev);
	return true;
}

void
egfx_host_request_redraw (egfx_host_t *h)
{
	if (!h || h->native_container
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	if (h->wake_ev) SetEvent(h->wake_ev);
}

bool
egfx_host_run_on_gpu (egfx_host_t *h, bool (*fn)(void *ctx), void *ctx)
{
	if (!h || !fn || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	if (h->native_container)
		return fn(ctx);
	if (!h->thread)
		return false;
	EnterCriticalSection(&h->mu);
	h->gpu_op_fn = fn; h->gpu_op_ctx = ctx;
	h->gpu_op_pending = true; h->gpu_op_ok = false;
	LeaveCriticalSection(&h->mu);
	ResetEvent(h->op_done);
	SetEvent(h->wake_ev);
	if (WaitForSingleObject(h->op_done, 2500) != WAIT_OBJECT_0) return false;
	EnterCriticalSection(&h->mu);
	bool ok = h->gpu_op_ok;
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
	if (WaitForSingleObject(h->op_done, 2500) != WAIT_OBJECT_0) return false;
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
	if (h->native_container) {
		w32_restore_emacs_focus(h);
		if (h->surf && h->surf->vtable && h->surf->vtable->destroy
		    && h->surf->provider_user) {
			h->surf->vtable->destroy(h->surf->provider_user);
			h->surf->provider_user = NULL;
		}
	}
	if (h->wake_ev) SetEvent(h->wake_ev);
	if (h->thread) { WaitForSingleObject(h->thread, 3000); CloseHandle(h->thread); }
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
