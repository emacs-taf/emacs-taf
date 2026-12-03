/* egfx_webview_win32.c --- Pure C COM Windows WebView2 backend (zero SDK headers)  -*- c-file-style: "linux" -*-

   Hosts Microsoft Edge WebView2 inside `egfx''s pure native Win32 child `HWND'
   (`EGFX_PLATFORM_WIN32' / `EGFX_GPU_NONE').  Requires zero external WebView2
   SDK headers and zero bundled NuGet DLLs: loads `WebView2Loader.dll' if
   present, otherwise locates the installed Edge WebView2 Runtime directly via
   the official Windows Registry client key (`{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}')
   and invokes `CreateWebViewEnvironmentWithOptionsInternal'.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif
#ifndef COBJMACROS
#  define COBJMACROS
#endif

#include <windows.h>
#include <objbase.h>
#include <shlwapi.h>

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "egfx_webview_internal.h"

/* -------------------------------------------------------------------------
   Minimal official WebView2 COM interface definitions (exact vtable order)
   ------------------------------------------------------------------------- */

typedef struct EventRegistrationToken { int64_t value; } EventRegistrationToken;

typedef struct ICoreWebView2Environment ICoreWebView2Environment;
typedef struct ICoreWebView2Controller  ICoreWebView2Controller;
typedef struct ICoreWebView2            ICoreWebView2;
typedef struct ICoreWebView2NavigationStartingEventArgs ICoreWebView2NavigationStartingEventArgs;
typedef struct ICoreWebView2NavigationCompletedEventArgs ICoreWebView2NavigationCompletedEventArgs;
typedef struct ICoreWebView2SourceChangedEventArgs ICoreWebView2SourceChangedEventArgs;
typedef struct ICoreWebView2NewWindowRequestedEventArgs ICoreWebView2NewWindowRequestedEventArgs;
typedef struct ICoreWebView2AcceleratorKeyPressedEventArgs ICoreWebView2AcceleratorKeyPressedEventArgs;

/* Handler base: all WebView2 Invoke(sender/hr, arg) handlers share IUnknown + Invoke */
typedef struct wv2_handler_env   wv2_handler_env_t;
typedef struct wv2_handler_ctrl  wv2_handler_ctrl_t;
typedef struct wv2_handler_ev    wv2_handler_ev_t;
typedef struct wv2_handler_js    wv2_handler_js_t;

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(ICoreWebView2Environment *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(ICoreWebView2Environment *);
	ULONG   (STDMETHODCALLTYPE *Release)(ICoreWebView2Environment *);
	HRESULT (STDMETHODCALLTYPE *CreateCoreWebView2Controller)(ICoreWebView2Environment *, HWND, void *);
	HRESULT (STDMETHODCALLTYPE *CreateWebResourceResponse)(ICoreWebView2Environment *, void *, int, LPCWSTR, LPCWSTR, void **);
	HRESULT (STDMETHODCALLTYPE *get_BrowserVersionString)(ICoreWebView2Environment *, LPWSTR *);
} ICoreWebView2EnvironmentVtbl;
struct ICoreWebView2Environment { const ICoreWebView2EnvironmentVtbl *lpVtbl; };

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(ICoreWebView2Controller *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(ICoreWebView2Controller *);
	ULONG   (STDMETHODCALLTYPE *Release)(ICoreWebView2Controller *);
	HRESULT (STDMETHODCALLTYPE *get_IsVisible)(ICoreWebView2Controller *, BOOL *);
	HRESULT (STDMETHODCALLTYPE *put_IsVisible)(ICoreWebView2Controller *, BOOL);
	HRESULT (STDMETHODCALLTYPE *get_Bounds)(ICoreWebView2Controller *, RECT *);
	HRESULT (STDMETHODCALLTYPE *put_Bounds)(ICoreWebView2Controller *, RECT);
	HRESULT (STDMETHODCALLTYPE *get_ZoomFactor)(ICoreWebView2Controller *, double *);
	HRESULT (STDMETHODCALLTYPE *put_ZoomFactor)(ICoreWebView2Controller *, double);
	HRESULT (STDMETHODCALLTYPE *add_ZoomFactorChanged)(ICoreWebView2Controller *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_ZoomFactorChanged)(ICoreWebView2Controller *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *SetBoundsAndZoomFactor)(ICoreWebView2Controller *, RECT, double);
	HRESULT (STDMETHODCALLTYPE *MoveFocus)(ICoreWebView2Controller *, int);
	HRESULT (STDMETHODCALLTYPE *add_MoveFocusRequested)(ICoreWebView2Controller *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_MoveFocusRequested)(ICoreWebView2Controller *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_GotFocus)(ICoreWebView2Controller *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_GotFocus)(ICoreWebView2Controller *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_LostFocus)(ICoreWebView2Controller *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_LostFocus)(ICoreWebView2Controller *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_AcceleratorKeyPressed)(ICoreWebView2Controller *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_AcceleratorKeyPressed)(ICoreWebView2Controller *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *get_ParentWindow)(ICoreWebView2Controller *, HWND *);
	HRESULT (STDMETHODCALLTYPE *put_ParentWindow)(ICoreWebView2Controller *, HWND);
	HRESULT (STDMETHODCALLTYPE *NotifyParentWindowPositionChanged)(ICoreWebView2Controller *);
	HRESULT (STDMETHODCALLTYPE *Close)(ICoreWebView2Controller *);
	HRESULT (STDMETHODCALLTYPE *get_CoreWebView2)(ICoreWebView2Controller *, ICoreWebView2 **);
} ICoreWebView2ControllerVtbl;
struct ICoreWebView2Controller { const ICoreWebView2ControllerVtbl *lpVtbl; };

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(ICoreWebView2 *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(ICoreWebView2 *);
	ULONG   (STDMETHODCALLTYPE *Release)(ICoreWebView2 *);
	HRESULT (STDMETHODCALLTYPE *get_Settings)(ICoreWebView2 *, void **);
	HRESULT (STDMETHODCALLTYPE *get_Source)(ICoreWebView2 *, LPWSTR *);
	HRESULT (STDMETHODCALLTYPE *Navigate)(ICoreWebView2 *, LPCWSTR);
	HRESULT (STDMETHODCALLTYPE *NavigateToString)(ICoreWebView2 *, LPCWSTR);
	HRESULT (STDMETHODCALLTYPE *add_NavigationStarting)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_NavigationStarting)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_ContentLoading)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_ContentLoading)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_SourceChanged)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_SourceChanged)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_HistoryChanged)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_HistoryChanged)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_NavigationCompleted)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_NavigationCompleted)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_FrameNavigationStarting)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_FrameNavigationStarting)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_FrameNavigationCompleted)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_FrameNavigationCompleted)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_ScriptDialogOpening)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_ScriptDialogOpening)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_PermissionRequested)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_PermissionRequested)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_ProcessFailed)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_ProcessFailed)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *AddScriptToExecuteOnDocumentCreated)(ICoreWebView2 *, LPCWSTR, void *);
	HRESULT (STDMETHODCALLTYPE *RemoveScriptToExecuteOnDocumentCreated)(ICoreWebView2 *, LPCWSTR);
	HRESULT (STDMETHODCALLTYPE *ExecuteScript)(ICoreWebView2 *, LPCWSTR, void *);
	HRESULT (STDMETHODCALLTYPE *CapturePreview)(ICoreWebView2 *, int, void *, void *);
	HRESULT (STDMETHODCALLTYPE *Reload)(ICoreWebView2 *);
	HRESULT (STDMETHODCALLTYPE *PostWebMessageAsJson)(ICoreWebView2 *, LPCWSTR);
	HRESULT (STDMETHODCALLTYPE *PostWebMessageAsString)(ICoreWebView2 *, LPCWSTR);
	HRESULT (STDMETHODCALLTYPE *add_WebMessageReceived)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_WebMessageReceived)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *CallDevToolsProtocolMethod)(ICoreWebView2 *, LPCWSTR, LPCWSTR, void *);
	HRESULT (STDMETHODCALLTYPE *get_BrowserProcessId)(ICoreWebView2 *, UINT32 *);
	HRESULT (STDMETHODCALLTYPE *get_CanGoBack)(ICoreWebView2 *, BOOL *);
	HRESULT (STDMETHODCALLTYPE *get_CanGoForward)(ICoreWebView2 *, BOOL *);
	HRESULT (STDMETHODCALLTYPE *GoBack)(ICoreWebView2 *);
	HRESULT (STDMETHODCALLTYPE *GoForward)(ICoreWebView2 *);
	HRESULT (STDMETHODCALLTYPE *GetDevToolsProtocolEventReceiver)(ICoreWebView2 *, LPCWSTR, void **);
	HRESULT (STDMETHODCALLTYPE *Stop)(ICoreWebView2 *);
	HRESULT (STDMETHODCALLTYPE *add_NewWindowRequested)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_NewWindowRequested)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *add_DocumentTitleChanged)(ICoreWebView2 *, void *, EventRegistrationToken *);
	HRESULT (STDMETHODCALLTYPE *remove_DocumentTitleChanged)(ICoreWebView2 *, EventRegistrationToken);
	HRESULT (STDMETHODCALLTYPE *get_DocumentTitle)(ICoreWebView2 *, LPWSTR *);
} ICoreWebView2Vtbl;
struct ICoreWebView2 { const ICoreWebView2Vtbl *lpVtbl; };

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(ICoreWebView2NewWindowRequestedEventArgs *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(ICoreWebView2NewWindowRequestedEventArgs *);
	ULONG   (STDMETHODCALLTYPE *Release)(ICoreWebView2NewWindowRequestedEventArgs *);
	HRESULT (STDMETHODCALLTYPE *get_Uri)(ICoreWebView2NewWindowRequestedEventArgs *, LPWSTR *);
	HRESULT (STDMETHODCALLTYPE *put_NewWindow)(ICoreWebView2NewWindowRequestedEventArgs *, ICoreWebView2 *);
	HRESULT (STDMETHODCALLTYPE *get_NewWindow)(ICoreWebView2NewWindowRequestedEventArgs *, ICoreWebView2 **);
	HRESULT (STDMETHODCALLTYPE *put_Handled)(ICoreWebView2NewWindowRequestedEventArgs *, BOOL);
	HRESULT (STDMETHODCALLTYPE *get_Handled)(ICoreWebView2NewWindowRequestedEventArgs *, BOOL *);
} ICoreWebView2NewWindowRequestedEventArgsVtbl;
struct ICoreWebView2NewWindowRequestedEventArgs { const ICoreWebView2NewWindowRequestedEventArgsVtbl *lpVtbl; };

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(ICoreWebView2AcceleratorKeyPressedEventArgs *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(ICoreWebView2AcceleratorKeyPressedEventArgs *);
	ULONG   (STDMETHODCALLTYPE *Release)(ICoreWebView2AcceleratorKeyPressedEventArgs *);
	HRESULT (STDMETHODCALLTYPE *get_KeyEventKind)(ICoreWebView2AcceleratorKeyPressedEventArgs *, int *);
	HRESULT (STDMETHODCALLTYPE *get_VirtualKey)(ICoreWebView2AcceleratorKeyPressedEventArgs *, UINT *);
	HRESULT (STDMETHODCALLTYPE *get_KeyEventLParam)(ICoreWebView2AcceleratorKeyPressedEventArgs *, INT *);
	HRESULT (STDMETHODCALLTYPE *get_PhysicalKeyStatus)(ICoreWebView2AcceleratorKeyPressedEventArgs *, void *);
	HRESULT (STDMETHODCALLTYPE *get_Handled)(ICoreWebView2AcceleratorKeyPressedEventArgs *, BOOL *);
	HRESULT (STDMETHODCALLTYPE *put_Handled)(ICoreWebView2AcceleratorKeyPressedEventArgs *, BOOL);
} ICoreWebView2AcceleratorKeyPressedEventArgsVtbl;
struct ICoreWebView2AcceleratorKeyPressedEventArgs { const ICoreWebView2AcceleratorKeyPressedEventArgsVtbl *lpVtbl; };

/* -------------------------------------------------------------------------
   Runtime WebView2 discovery (WebView2Loader.dll or Edge Runtime Registry)
   ------------------------------------------------------------------------- */

typedef HRESULT (STDAPICALLTYPE *pfn_CreateEnvWithOptions)(
	PCWSTR browserExecutableFolder, PCWSTR userDataFolder,
	void *envOptions, void *envCreatedHandler);

typedef HRESULT (STDAPICALLTYPE *pfn_CreateEnvInternal)(
	BOOL isRuntime, int runtimeType, PCWSTR userDataFolder,
	void *envOptions, void *envCreatedHandler);

static bool                     g_wv2_probed = false;
static bool                     g_wv2_ok = false;
static HMODULE                  g_wv2_dll = NULL;
static pfn_CreateEnvWithOptions g_wv2_create_loader = NULL;
static pfn_CreateEnvInternal    g_wv2_create_internal = NULL;

static bool
wv2_try_embedded_from_key (HKEY root, const wchar_t *subkey)
{
	HKEY hkey = NULL;
	if (RegOpenKeyExW(root, subkey, 0, KEY_READ, &hkey) != ERROR_SUCCESS)
		return false;
	wchar_t loc[MAX_PATH] = {0};
	DWORD sz = sizeof loc;
	LONG r = RegQueryValueExW(hkey, L"location", NULL, NULL, (LPBYTE) loc, &sz);
	wchar_t ver[128] = {0};
	DWORD vsz = sizeof ver;
	LONG rv = RegQueryValueExW(hkey, L"pv", NULL, NULL, (LPBYTE) ver, &vsz);
	RegCloseKey(hkey);
	if (rv != ERROR_SUCCESS || !ver[0])
		return false;

	wchar_t dll_path[MAX_PATH * 2];
#if defined(_M_ARM64) || defined(__aarch64__)
	const wchar_t *arch = L"arm64";
#elif defined(_WIN64)
	const wchar_t *arch = L"x64";
#else
	const wchar_t *arch = L"x86";
#endif
	if (r == ERROR_SUCCESS && loc[0]) {
		swprintf(dll_path, MAX_PATH * 2,
		         L"%ls\\%ls\\EBWebView\\%ls\\EmbeddedBrowserWebView.dll",
		         loc, ver, arch);
	} else {
		wchar_t base[MAX_PATH] = {0};
		if (!GetEnvironmentVariableW(L"ProgramFiles(x86)", base, MAX_PATH))
			GetEnvironmentVariableW(L"ProgramFiles", base, MAX_PATH);
		swprintf(dll_path, MAX_PATH * 2,
		         L"%ls\\Microsoft\\EdgeWebView\\Application\\%ls\\EBWebView\\%ls\\EmbeddedBrowserWebView.dll",
		         base, ver, arch);
	}
	HMODULE h = LoadLibraryExW(dll_path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
	if (!h)
		return false;
	pfn_CreateEnvInternal fn = (pfn_CreateEnvInternal)
		(void *) GetProcAddress(h, "CreateWebViewEnvironmentWithOptionsInternal");
	if (!fn) {
		FreeLibrary(h);
		return false;
	}
	g_wv2_dll = h;
	g_wv2_create_internal = fn;
	return true;
}

static bool
wv2_ensure_loaded (void)
{
	if (g_wv2_probed)
		return g_wv2_ok;
	g_wv2_probed = true;

	HMODULE h = LoadLibraryW(L"WebView2Loader.dll");
	if (h) {
		pfn_CreateEnvWithOptions fn = (pfn_CreateEnvWithOptions)
			(void *) GetProcAddress(h, "CreateCoreWebView2EnvironmentWithOptions");
		if (fn) {
			g_wv2_dll = h;
			g_wv2_create_loader = fn;
			g_wv2_ok = true;
			return true;
		}
		FreeLibrary(h);
	}

	static const wchar_t *k_wow =
		L"SOFTWARE\\WOW6432Node\\Microsoft\\EdgeUpdate\\Clients\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";
	static const wchar_t *k_nat =
		L"SOFTWARE\\Microsoft\\EdgeUpdate\\Clients\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";
	if (wv2_try_embedded_from_key(HKEY_LOCAL_MACHINE, k_wow)
	    || wv2_try_embedded_from_key(HKEY_LOCAL_MACHINE, k_nat)
	    || wv2_try_embedded_from_key(HKEY_CURRENT_USER, k_nat)) {
		g_wv2_ok = true;
		return true;
	}
	return false;
}

/* -------------------------------------------------------------------------
   UTF-8 <-> UTF-16 helpers
   ------------------------------------------------------------------------- */

static wchar_t *
utf8_to_wide (const char *s)
{
	if (!s) s = "";
	int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
	if (n <= 0) return NULL;
	wchar_t *w = malloc((size_t) n * sizeof(wchar_t));
	if (!w) return NULL;
	MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n);
	return w;
}

static char *
wide_to_utf8 (const wchar_t *w)
{
	if (!w) w = L"";
	int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
	if (n <= 0) {
		char *e = malloc(1);
		if (e) e[0] = '\0';
		return e;
	}
	char *u = malloc((size_t) n);
	if (!u) return NULL;
	WideCharToMultiByte(CP_UTF8, 0, w, -1, u, n, NULL, NULL);
	return u;
}

/* -------------------------------------------------------------------------
   WebView2 instance & COM callback wrappers
   ------------------------------------------------------------------------- */

struct egfx_wv {
	egfx_wv_callbacks_t        cbs;
	void                      *cb_ctx;
	HWND                       hwnd;
	ICoreWebView2Environment  *env;
	ICoreWebView2Controller   *ctrl;
	ICoreWebView2             *view;
	bool                       loading;
	bool                       allow_web_focus;
	bool                       focused;
	bool                       destroyed;
	double                     pending_zoom;
	char                      *pending_url;
	char                      *pending_html;
	int                        last_w;
	int                        last_h;

	/* Detached handler pointers cleared on destroy */
	wv2_handler_env_t         *h_env;
	wv2_handler_ctrl_t        *h_ctrl;
	wv2_handler_ev_t          *h_evs[12];
	int                        h_ev_count;
};

static void
wv2_emit_nav (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->view || !wv->cbs.on_nav_changed)
		return;
	LPWSTR wurl = NULL;
	BOOL back = FALSE, fwd = FALSE;
	wv->view->lpVtbl->get_Source(wv->view, &wurl);
	wv->view->lpVtbl->get_CanGoBack(wv->view, &back);
	wv->view->lpVtbl->get_CanGoForward(wv->view, &fwd);
	char *url = wide_to_utf8(wurl);
	if (wurl) CoTaskMemFree(wurl);
	wv->cbs.on_nav_changed(
		wv->cb_ctx, url ? url : "", wv->loading,
		wv->loading ? 0.5 : 1.0, back != FALSE, fwd != FALSE);
	free(url);
}

/* Generic COM handler helper (single Invoke method) */
typedef HRESULT (STDMETHODCALLTYPE *wv2_ev_fn)(wv2_handler_ev_t *, void *, void *);
typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(void *);
	ULONG   (STDMETHODCALLTYPE *Release)(void *);
	HRESULT (STDMETHODCALLTYPE *Invoke)(void *, void *, void *);
} wv2_generic_vtbl_t;

struct wv2_handler_ev {
	const wv2_generic_vtbl_t *lpVtbl;
	LONG                      ref;
	egfx_wv_t                *wv;
	int                       kind;
};

struct wv2_handler_env {
	const wv2_generic_vtbl_t *lpVtbl;
	LONG                      ref;
	egfx_wv_t                *wv;
};

struct wv2_handler_ctrl {
	const wv2_generic_vtbl_t *lpVtbl;
	LONG                      ref;
	egfx_wv_t                *wv;
};

struct wv2_handler_js {
	const wv2_generic_vtbl_t *lpVtbl;
	LONG                      ref;
	egfx_wv_t                *wv;
	int64_t                   req_id;
	bool                      is_find;
};

enum {
	EV_NAV_START = 1,
	EV_NAV_DONE  = 2,
	EV_SRC_CHG   = 3,
	EV_HIST_CHG  = 4,
	EV_TITLE_CHG = 5,
	EV_NEW_WIN   = 6,
	EV_GOT_FOCUS = 7,
	EV_LOST_FOC  = 8,
	EV_ACCEL_KEY = 9
};

static void
wv2_emit_title (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->view || !wv->cbs.on_title_changed)
		return;
	LPWSTR wt = NULL;
	if (FAILED(wv->view->lpVtbl->get_DocumentTitle(wv->view, &wt)))
		return;
	char *t = wide_to_utf8(wt);
	if (wt) CoTaskMemFree(wt);
	if (t) {
		wv->cbs.on_title_changed(wv->cb_ctx, t);
		free(t);
	}
}

static bool
wv2_focus_parent (egfx_wv_t *wv)
{
	if (!wv || !wv->hwnd)
		return false;
	HWND par = GetParent(wv->hwnd);
	if (!par)
		return false;
	/* Emacs on Windows owns frame HWNDs on its GUI message thread while
	   dynamic modules run on the Lisp thread; attach input queues briefly
	   so Win32 SetFocus can transfer focus back across those two threads. */
	DWORD cur_tid = GetCurrentThreadId();
	DWORD par_tid = GetWindowThreadProcessId(par, NULL);
	bool attached = false;
	if (par_tid && par_tid != cur_tid)
		attached = AttachThreadInput(cur_tid, par_tid, TRUE) != FALSE;
	HWND prev = SetFocus(par);
	if (attached)
		AttachThreadInput(cur_tid, par_tid, FALSE);
	if (wv->focused) {
		wv->focused = false;
		if (wv->cbs.on_focus_changed)
			wv->cbs.on_focus_changed(wv->cb_ctx, false);
	}
	return prev != NULL || GetFocus() == par || !wv->focused;
}

static const GUID WV2_IID_IMarshal = {
	0x00000003, 0x0000, 0x0000, { 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 }
};
static const GUID WV2_IID_IStdMarshalInfo = {
	0x00000018, 0x0000, 0x0000, { 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 }
};
static const GUID WV2_IID_IExternalConnection = {
	0x00000019, 0x0000, 0x0000, { 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 }
};
static const GUID WV2_IID_IMarshal2 = {
	0x000001cf, 0x0000, 0x0000, { 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 }
};
static const GUID WV2_IID_IDispatch = {
	0x00020400, 0x0000, 0x0000, { 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 }
};
static const GUID WV2_IID_IInspectable = {
	0xAF86E2E0, 0xB12D, 0x4C6A, { 0x9C, 0x5A, 0xD7, 0xAA, 0x65, 0x10, 0x1E, 0x90 }
};
static const GUID WV2_IID_IAgileObject = {
	0x94EA2B94, 0xE9CC, 0x49E0, { 0xC0, 0xFF, 0xEE, 0x64, 0xCA, 0x8F, 0x5B, 0x90 }
};

static HRESULT STDMETHODCALLTYPE
gen_qi (void *self, REFIID riid, void **out)
{
	if (!out) return E_POINTER;
	if (!riid
	    || IsEqualGUID(riid, &WV2_IID_IMarshal)
	    || IsEqualGUID(riid, &WV2_IID_IStdMarshalInfo)
	    || IsEqualGUID(riid, &WV2_IID_IExternalConnection)
	    || IsEqualGUID(riid, &WV2_IID_IMarshal2)
	    || IsEqualGUID(riid, &WV2_IID_IDispatch)
	    || IsEqualGUID(riid, &WV2_IID_IInspectable)
	    || IsEqualGUID(riid, &WV2_IID_IAgileObject)) {
		*out = NULL;
		return E_NOINTERFACE;
	}
	*out = self;
	((wv2_handler_ev_t *) self)->lpVtbl->AddRef(self);
	return S_OK;
}

static ULONG STDMETHODCALLTYPE
gen_addref (void *self)
{
	return (ULONG) InterlockedIncrement(&((wv2_handler_ev_t *) self)->ref);
}

static ULONG STDMETHODCALLTYPE
gen_release (void *self)
{
	LONG r = InterlockedDecrement(&((wv2_handler_ev_t *) self)->ref);
	if (r == 0)
		free(self);
	return (ULONG) r;
}

static HRESULT STDMETHODCALLTYPE
ev_invoke (void *self, void *sender, void *args)
{
	(void) sender;
	wv2_handler_ev_t *h = (wv2_handler_ev_t *) self;
	egfx_wv_t *wv = h->wv;
	if (!wv || wv->destroyed)
		return S_OK;
	switch (h->kind) {
	case EV_NAV_START:
		wv->loading = true;
		wv2_emit_nav(wv);
		break;
	case EV_NAV_DONE:
		wv->loading = false;
		wv2_emit_nav(wv);
		wv2_emit_title(wv);
		break;
	case EV_SRC_CHG:
	case EV_HIST_CHG:
		wv2_emit_nav(wv);
		break;
	case EV_TITLE_CHG:
		wv2_emit_title(wv);
		break;
	case EV_NEW_WIN:
		if (args) {
			ICoreWebView2NewWindowRequestedEventArgs *ea =
				(ICoreWebView2NewWindowRequestedEventArgs *) args;
			LPWSTR wu = NULL;
			if (SUCCEEDED(ea->lpVtbl->get_Uri(ea, &wu)) && wu) {
				char *u = wide_to_utf8(wu);
				CoTaskMemFree(wu);
				if (u && u[0] && wv->cbs.on_new_window)
					wv->cbs.on_new_window(wv->cb_ctx, u);
				free(u);
			}
			ea->lpVtbl->put_Handled(ea, TRUE);
		}
		break;
	case EV_GOT_FOCUS:
		/* Reject programmatic focus hijacks (<input autofocus> / JS el.focus())
		   while Emacs owns keyboard mode (`allow_web_focus == false'). */
		if (!wv->allow_web_focus) {
			bool user_click = ((GetKeyState(VK_LBUTTON)
			                    | GetAsyncKeyState(VK_LBUTTON)
			                    | GetKeyState(VK_RBUTTON)
			                    | GetAsyncKeyState(VK_RBUTTON)
			                    | GetKeyState(VK_MBUTTON)
			                    | GetAsyncKeyState(VK_MBUTTON)) & 0x8000) != 0;
			if (user_click) {
				wv->allow_web_focus = true;
			} else {
				wv2_focus_parent(wv);
				break;
			}
		}
		if (!wv->focused) {
			wv->focused = true;
			if (wv->cbs.on_focus_changed)
				wv->cbs.on_focus_changed(wv->cb_ctx, true);
		}
		break;
	case EV_LOST_FOC:
		wv->allow_web_focus = false;
		if (wv->focused) {
			wv->focused = false;
			if (wv->cbs.on_focus_changed)
				wv->cbs.on_focus_changed(wv->cb_ctx, false);
		}
		break;
	case EV_ACCEL_KEY:
		if (args) {
			ICoreWebView2AcceleratorKeyPressedEventArgs *ea =
				(ICoreWebView2AcceleratorKeyPressedEventArgs *) args;
			int kind = 0;
			UINT vk = 0;
			ea->lpVtbl->get_KeyEventKind(ea, &kind);
			ea->lpVtbl->get_VirtualKey(ea, &vk);
			/* 0 = KeyDown, 2 = SystemKeyDown */
			if (kind == 0) {
				bool ctrl = ((GetKeyState(VK_CONTROL) | GetAsyncKeyState(VK_CONTROL)) & 0x8000) != 0;
				bool alt  = ((GetKeyState(VK_MENU) | GetAsyncKeyState(VK_MENU)) & 0x8000) != 0;
				if ((vk == VK_ESCAPE && !ctrl && !alt)
				    || (vk == 'G' && ctrl && !alt)) {
					ea->lpVtbl->put_Handled(ea, TRUE);
					wv->allow_web_focus = false;
					wv2_focus_parent(wv);
				}
			}
		}
		break;
	default:
		break;
	}
	return S_OK;
}

static const wv2_generic_vtbl_t g_ev_vtbl = {
	gen_qi, gen_addref, gen_release, ev_invoke
};

static wv2_handler_ev_t *
wv2_make_ev_handler (egfx_wv_t *wv, int kind)
{
	wv2_handler_ev_t *h = calloc(1, sizeof *h);
	if (!h) return NULL;
	h->lpVtbl = &g_ev_vtbl;
	h->ref = 1;
	h->wv = wv;
	h->kind = kind;
	if (wv->h_ev_count < 12)
		wv->h_evs[wv->h_ev_count++] = h;
	return h;
}

static HRESULT STDMETHODCALLTYPE
js_invoke (void *self, void *hr_as_ptr, void *json_as_ptr)
{
	wv2_handler_js_t *h = (wv2_handler_js_t *) self;
	HRESULT hr = (HRESULT) (intptr_t) hr_as_ptr;
	LPCWSTR json = (LPCWSTR) json_as_ptr;
	egfx_wv_t *wv = h->wv;
	if (wv && !wv->destroyed) {
		char *u = wide_to_utf8(json);
		if (h->is_find) {
			bool found = SUCCEEDED(hr) && u && strcmp(u, "true") == 0;
			if (wv->cbs.on_find_result)
				wv->cbs.on_find_result(wv->cb_ctx, found, found ? 1 : 0);
		} else if (wv->cbs.on_js_result) {
			wv->cbs.on_js_result(wv->cb_ctx, h->req_id, SUCCEEDED(hr), u ? u : "");
		}
		free(u);
	}
	return S_OK;
}

static const wv2_generic_vtbl_t g_js_vtbl = {
	gen_qi, gen_addref, gen_release, js_invoke
};

static HRESULT STDMETHODCALLTYPE
ctrl_invoke (void *self, void *hr_as_ptr, void *ctrl_ptr)
{
	wv2_handler_ctrl_t *h = (wv2_handler_ctrl_t *) self;
	HRESULT hr = (HRESULT) (intptr_t) hr_as_ptr;
	ICoreWebView2Controller *ctrl = (ICoreWebView2Controller *) ctrl_ptr;
	egfx_wv_t *wv = h->wv;
	if (!wv || wv->destroyed || FAILED(hr) || !ctrl)
		return S_OK;

	wv->ctrl = ctrl;
	ctrl->lpVtbl->AddRef(ctrl);
	ctrl->lpVtbl->get_CoreWebView2(ctrl, &wv->view);

	RECT r = { 0, 0, wv->last_w > 0 ? wv->last_w : 640, wv->last_h > 0 ? wv->last_h : 480 };
	GetClientRect(wv->hwnd, &r);
	ctrl->lpVtbl->put_Bounds(ctrl, r);
	ctrl->lpVtbl->put_IsVisible(ctrl, TRUE);
	if (wv->pending_zoom > 0.0)
		ctrl->lpVtbl->put_ZoomFactor(ctrl, wv->pending_zoom);

	EventRegistrationToken tok;
#define WV2_REG_CTRL(method, kind)                                     \
	do {                                                           \
		wv2_handler_ev_t *_eh = wv2_make_ev_handler(wv, kind); \
		if (_eh) {                                             \
			ctrl->lpVtbl->method(ctrl, _eh, &tok);         \
			_eh->lpVtbl->Release(_eh);                     \
		}                                                      \
	} while (0)
	WV2_REG_CTRL(add_GotFocus, EV_GOT_FOCUS);
	WV2_REG_CTRL(add_LostFocus, EV_LOST_FOC);
	WV2_REG_CTRL(add_AcceleratorKeyPressed, EV_ACCEL_KEY);
#undef WV2_REG_CTRL

	if (wv->view) {
#define WV2_REG_VIEW(method, kind)                                     \
	do {                                                           \
		wv2_handler_ev_t *_eh = wv2_make_ev_handler(wv, kind); \
		if (_eh) {                                             \
			wv->view->lpVtbl->method(wv->view, _eh, &tok); \
			_eh->lpVtbl->Release(_eh);                     \
		}                                                      \
	} while (0)
		WV2_REG_VIEW(add_NavigationStarting, EV_NAV_START);
		WV2_REG_VIEW(add_NavigationCompleted, EV_NAV_DONE);
		WV2_REG_VIEW(add_SourceChanged, EV_SRC_CHG);
		WV2_REG_VIEW(add_HistoryChanged, EV_HIST_CHG);
		WV2_REG_VIEW(add_DocumentTitleChanged, EV_TITLE_CHG);
		WV2_REG_VIEW(add_NewWindowRequested, EV_NEW_WIN);
#undef WV2_REG_VIEW

		if (wv->pending_url) {
			egfx_wv_load_url(wv, wv->pending_url);
			free(wv->pending_url);
			wv->pending_url = NULL;
		} else if (wv->pending_html) {
			egfx_wv_load_html(wv, wv->pending_html, NULL);
			free(wv->pending_html);
			wv->pending_html = NULL;
		}
	}
	return S_OK;
}

static const wv2_generic_vtbl_t g_ctrl_vtbl = {
	gen_qi, gen_addref, gen_release, ctrl_invoke
};

static HRESULT STDMETHODCALLTYPE
env_invoke (void *self, void *hr_as_ptr, void *env_ptr)
{
	wv2_handler_env_t *h = (wv2_handler_env_t *) self;
	HRESULT hr = (HRESULT) (intptr_t) hr_as_ptr;
	ICoreWebView2Environment *env = (ICoreWebView2Environment *) env_ptr;
	egfx_wv_t *wv = h->wv;
	if (!wv || wv->destroyed || FAILED(hr) || !env)
		return S_OK;

	wv->env = env;
	env->lpVtbl->AddRef(env);

	wv2_handler_ctrl_t *ch = calloc(1, sizeof *ch);
	if (!ch)
		return E_OUTOFMEMORY;
	ch->lpVtbl = &g_ctrl_vtbl;
	ch->ref = 1;
	ch->wv = wv;
	wv->h_ctrl = ch;
	env->lpVtbl->CreateCoreWebView2Controller(env, wv->hwnd, ch);
	ch->lpVtbl->Release(ch);
	return S_OK;
}

static const wv2_generic_vtbl_t g_env_vtbl = {
	gen_qi, gen_addref, gen_release, env_invoke
};

/* -------------------------------------------------------------------------
   Public C backend implementation
   ------------------------------------------------------------------------- */

bool
egfx_wv_backend_available (void)
{
	return wv2_ensure_loaded();
}

const char *
egfx_wv_backend_name (void)
{
	return wv2_ensure_loaded() ? "webview2" : "unsupported";
}

egfx_wv_t *
egfx_wv_create (const egfx_raw_window_handle_t *raw,
                const char *profile_dir,
                const egfx_wv_callbacks_t *cbs,
                void *cb_ctx)
{
	if (!raw || raw->platform != EGFX_PLATFORM_WIN32 || !raw->handle.win32.hwnd)
		return NULL;
	if (!wv2_ensure_loaded())
		return NULL;

	CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);

	egfx_wv_t *wv = calloc(1, sizeof *wv);
	if (!wv)
		return NULL;
	if (cbs)
		wv->cbs = *cbs;
	wv->cb_ctx = cb_ctx;
	wv->hwnd = (HWND) raw->handle.win32.hwnd;

	wv2_handler_env_t *eh = calloc(1, sizeof *eh);
	if (!eh) {
		free(wv);
		return NULL;
	}
	eh->lpVtbl = &g_env_vtbl;
	eh->ref = 1;
	eh->wv = wv;
	wv->h_env = eh;

	wchar_t *wprof = (profile_dir && profile_dir[0]) ? utf8_to_wide(profile_dir) : NULL;
	HRESULT hr = E_FAIL;
	if (g_wv2_create_loader)
		hr = g_wv2_create_loader(NULL, wprof, NULL, eh);
	else if (g_wv2_create_internal)
		hr = g_wv2_create_internal(TRUE, 0, wprof, NULL, eh);
	free(wprof);
	eh->lpVtbl->Release(eh);

	if (FAILED(hr)) {
		wv->destroyed = true;
		free(wv);
		return NULL;
	}
	return wv;
}

void
egfx_wv_resize (egfx_wv_t *wv, int phys_w, int phys_h, double scale)
{
	(void) scale;
	if (!wv || wv->destroyed)
		return;
	wv->last_w = phys_w;
	wv->last_h = phys_h;
	if (wv->ctrl) {
		RECT r = { 0, 0, phys_w > 0 ? phys_w : 1, phys_h > 0 ? phys_h : 1 };
		wv->ctrl->lpVtbl->put_Bounds(wv->ctrl, r);
		wv->ctrl->lpVtbl->NotifyParentWindowPositionChanged(wv->ctrl);
	}
}

void
egfx_wv_destroy (egfx_wv_t *wv)
{
	if (!wv)
		return;
	wv->destroyed = true;
	if (wv->h_env)  wv->h_env->wv = NULL;
	if (wv->h_ctrl) wv->h_ctrl->wv = NULL;
	for (int i = 0; i < wv->h_ev_count; i++) {
		if (wv->h_evs[i])
			wv->h_evs[i]->wv = NULL;
	}
	if (wv->view) {
		wv->view->lpVtbl->Stop(wv->view);
		wv->view->lpVtbl->Release(wv->view);
		wv->view = NULL;
	}
	if (wv->ctrl) {
		wv->ctrl->lpVtbl->Close(wv->ctrl);
		wv->ctrl->lpVtbl->Release(wv->ctrl);
		wv->ctrl = NULL;
	}
	if (wv->env) {
		wv->env->lpVtbl->Release(wv->env);
		wv->env = NULL;
	}
	free(wv->pending_url);
	free(wv->pending_html);
	free(wv);
}

static char *
wv2_strdup (const char *s)
{
	if (!s)
		return NULL;
	size_t n = strlen(s) + 1;
	char *out = malloc(n);
	if (out)
		memcpy(out, s, n);
	return out;
}

bool
egfx_wv_load_url (egfx_wv_t *wv, const char *url)
{
	if (!wv || wv->destroyed || !url || !url[0])
		return false;
	if (!wv->view) {
		free(wv->pending_url);
		wv->pending_url = wv2_strdup(url);
		return true;
	}
	wchar_t *w = utf8_to_wide(url);
	if (!w) return false;
	HRESULT hr = wv->view->lpVtbl->Navigate(wv->view, w);
	free(w);
	return SUCCEEDED(hr);
}

bool
egfx_wv_load_html (egfx_wv_t *wv, const char *html, const char *base_url)
{
	(void) base_url;
	if (!wv || wv->destroyed || !html)
		return false;
	if (!wv->view) {
		free(wv->pending_html);
		wv->pending_html = wv2_strdup(html);
		return true;
	}
	wchar_t *w = utf8_to_wide(html);
	if (!w) return false;
	HRESULT hr = wv->view->lpVtbl->NavigateToString(wv->view, w);
	free(w);
	return SUCCEEDED(hr);
}

bool egfx_wv_go_back (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->view) return false;
	return SUCCEEDED(wv->view->lpVtbl->GoBack(wv->view));
}

bool egfx_wv_go_forward (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->view) return false;
	return SUCCEEDED(wv->view->lpVtbl->GoForward(wv->view));
}

bool egfx_wv_reload (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->view) return false;
	return SUCCEEDED(wv->view->lpVtbl->Reload(wv->view));
}

bool egfx_wv_stop (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->view) return false;
	return SUCCEEDED(wv->view->lpVtbl->Stop(wv->view));
}

bool egfx_wv_set_zoom (egfx_wv_t *wv, double zoom)
{
	if (!wv || wv->destroyed) return false;
	if (zoom < 0.25) zoom = 0.25;
	if (zoom > 5.0)  zoom = 5.0;
	wv->pending_zoom = zoom;
	if (!wv->ctrl) return true;
	return SUCCEEDED(wv->ctrl->lpVtbl->put_ZoomFactor(wv->ctrl, zoom));
}

double egfx_wv_get_zoom (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed) return 1.0;
	if (!wv->ctrl) return wv->pending_zoom > 0.0 ? wv->pending_zoom : 1.0;
	double z = 1.0;
	wv->ctrl->lpVtbl->get_ZoomFactor(wv->ctrl, &z);
	return z;
}

static bool
wv2_exec_js_internal (egfx_wv_t *wv, int64_t req_id, const char *script, bool is_find)
{
	if (!wv || wv->destroyed || !wv->view || !script)
		return false;
	wchar_t *w = utf8_to_wide(script);
	if (!w) return false;
	wv2_handler_js_t *h = calloc(1, sizeof *h);
	if (!h) { free(w); return false; }
	h->lpVtbl = &g_js_vtbl;
	h->ref = 1;
	h->wv = wv;
	h->req_id = req_id;
	h->is_find = is_find;
	HRESULT hr = wv->view->lpVtbl->ExecuteScript(wv->view, w, h);
	h->lpVtbl->Release(h);
	free(w);
	return SUCCEEDED(hr);
}

bool egfx_wv_eval_js (egfx_wv_t *wv, int64_t req_id, const char *script)
{
	return wv2_exec_js_internal(wv, req_id, script, false);
}

bool egfx_wv_find (egfx_wv_t *wv, const char *query, bool backward, bool case_sensitive)
{
	if (!wv || wv->destroyed || !wv->view || !query)
		return false;
	if (!query[0])
		return egfx_wv_find_clear(wv);
	/* Escape query into a safe JS string literal and call window.find(). */
	size_t n = strlen(query);
	size_t cap = n * 6 + 128;
	char *js = malloc(cap);
	if (!js) return false;
	size_t pos = (size_t) snprintf(js, cap, "window.find(\"");
	for (size_t i = 0; i < n && pos + 8 < cap; i++) {
		unsigned char c = (unsigned char) query[i];
		if (c == '\\' || c == '"') {
			js[pos++] = '\\';
			js[pos++] = (char) c;
		} else if (c < 0x20) {
			pos += (size_t) snprintf(js + pos, cap - pos, "\\u%04x", c);
		} else {
			js[pos++] = (char) c;
		}
	}
	snprintf(js + pos, cap - pos, "\",%s,%s,true,false,true,false)",
	         case_sensitive ? "true" : "false",
	         backward ? "true" : "false");
	bool ok = wv2_exec_js_internal(wv, 0, js, true);
	free(js);
	return ok;
}

bool egfx_wv_find_clear (egfx_wv_t *wv)
{
	return wv2_exec_js_internal(
		wv, 0,
		"try{var s=window.getSelection();if(s)s.removeAllRanges();}catch(e){}",
		false);
}

bool egfx_wv_focus (egfx_wv_t *wv, bool focus_web)
{
	if (!wv || wv->destroyed) return false;
	wv->allow_web_focus = focus_web;
	if (focus_web) {
		if (wv->ctrl) {
			HWND par = wv->hwnd ? GetParent(wv->hwnd) : NULL;
			DWORD cur_tid = GetCurrentThreadId();
			DWORD par_tid = par ? GetWindowThreadProcessId(par, NULL) : 0;
			bool attached = false;
			if (par_tid && par_tid != cur_tid)
				attached = AttachThreadInput(cur_tid, par_tid, TRUE) != FALSE;
			HRESULT hr = wv->ctrl->lpVtbl->MoveFocus(wv->ctrl, 0);
			if (attached)
				AttachThreadInput(cur_tid, par_tid, FALSE);
			if (SUCCEEDED(hr))
				return true;
		}
		wv->allow_web_focus = false;
		return false;
	}
	return wv2_focus_parent(wv);
}

bool egfx_wv_is_focused (egfx_wv_t *wv)
{
	return wv && !wv->destroyed && wv->focused;
}

char *egfx_wv_copy_url (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->view)
		return wide_to_utf8(L"");
	LPWSTR wu = NULL;
	wv->view->lpVtbl->get_Source(wv->view, &wu);
	char *u = wide_to_utf8(wu);
	if (wu) CoTaskMemFree(wu);
	return u;
}

char *egfx_wv_copy_title (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->view)
		return wide_to_utf8(L"");
	LPWSTR wt = NULL;
	wv->view->lpVtbl->get_DocumentTitle(wv->view, &wt);
	char *t = wide_to_utf8(wt);
	if (wt) CoTaskMemFree(wt);
	return t;
}

bool egfx_wv_is_loading (egfx_wv_t *wv) { return wv && !wv->destroyed && wv->loading; }

bool egfx_wv_can_go_back (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->view) return false;
	BOOL b = FALSE;
	wv->view->lpVtbl->get_CanGoBack(wv->view, &b);
	return b != FALSE;
}

bool egfx_wv_can_go_forward (egfx_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->view) return false;
	BOOL b = FALSE;
	wv->view->lpVtbl->get_CanGoForward(wv->view, &b);
	return b != FALSE;
}
