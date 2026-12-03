/* etaf_webview_macos.m --- Native macOS WKWebView backend for etaf-browser  -*- objc -*-

   Mounts a system multi-process `WKWebView' inside `egfx''s pure native
   `EgfxClipView' container (`EGFX_GPU_NONE').  Provides:
     - Persistent cookies & site storage (`WKWebsiteDataStore')
     - Dual-mode Emacs/Web focus tracking via KVO on `NSWindow.firstResponder'
     - Native macOS IME, trackpad smooth scrolling, hardware video & clipboard
       (`Cmd+C/V/X/A/Z/Shift+Z` routed directly to `WKContentView')
     - Instant escape back to Emacs on `C-g` or unmodified `Esc` (only when
       IME is not composing marked text)
     - Native `pageZoom`, native `WKFindConfiguration` search, async JS eval,
       and `target="_blank"` interception into new Emacs browser buffers.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "etaf_webview_internal.h"

static void *kEtafWvKVOContext = &kEtafWvKVOContext;

@class EtafWKWebView;
@class EtafWKDelegate;

struct etaf_wv {
	etaf_wv_callbacks_t cbs;
	void               *cb_ctx;
	__strong EtafWKWebView  *webview;
	__strong EtafWKDelegate *delegate;
	__weak NSView           *parent_view;
	bool                     last_focused;
	bool                     destroyed;
};

static char *
etaf_nsstr_dup (NSString *s)
{
	const char *u = s ? [s UTF8String] : "";
	if (!u)
		u = "";
	size_t n = strlen(u);
	char *out = malloc(n + 1);
	if (out)
		memcpy(out, u, n + 1);
	return out;
}

static void
etaf_macos_restore_emacs_focus (NSView *view)
{
	if (!view || !view.window)
		return;
	NSWindow *win = view.window;
	NSResponder *target = win.contentView;
	id del = win.delegate;
	if ([del isKindOfClass:[NSView class]]
	    && [(NSView *) del isDescendantOf:win.contentView])
		target = (NSResponder *) del;
	[win makeFirstResponder:target];
}

static NSUUID *
etaf_uuid_from_profile (const char *profile_dir)
{
	uint64_t h1 = 14695981039346656037ULL;
	uint64_t h2 = 1099511628211ULL ^ 0x9e3779b97f4a7c15ULL;
	if (profile_dir) {
		for (const unsigned char *p = (const unsigned char *) profile_dir; *p; p++) {
			h1 ^= (uint64_t) *p;
			h1 *= 1099511628211ULL;
			h2 ^= (uint64_t) (*p + 31u);
			h2 *= 1099511628211ULL;
		}
	}
	unsigned char bytes[16];
	for (int i = 0; i < 8; i++) {
		bytes[i]     = (unsigned char) ((h1 >> (i * 8)) & 0xffu);
		bytes[i + 8] = (unsigned char) ((h2 >> (i * 8)) & 0xffu);
	}
	bytes[6] = (unsigned char) ((bytes[6] & 0x0fu) | 0x50u); /* UUID v5 */
	bytes[8] = (unsigned char) ((bytes[8] & 0x3fu) | 0x80u); /* RFC 4122 */
	return [[NSUUID alloc] initWithUUIDBytes:bytes];
}

static void etaf_wv_sync_focus_state (etaf_wv_t *wv);
static void etaf_wv_emit_nav (etaf_wv_t *wv);

/* -------------------------------------------------------------------------
   EtafWKWebView subclass: focus KVO + clipboard & Emacs-escape key routing
   ------------------------------------------------------------------------- */

@interface EtafWKWebView : WKWebView
@property (nonatomic, assign) etaf_wv_t *owner;
@property (nonatomic, weak) NSWindow *observedWindow;
@property (nonatomic, assign) BOOL observingWindow;
- (void)etafDetachWindowObserver;
@end

static void
etaf_wv_emit_nav (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview || !wv->cbs.on_nav_changed)
		return;
	WKWebView *v = wv->webview;
	const char *url = v.URL.absoluteString ? [v.URL.absoluteString UTF8String] : "";
	wv->cbs.on_nav_changed(
		wv->cb_ctx,
		url ? url : "",
		v.isLoading ? true : false,
		(double) v.estimatedProgress,
		v.canGoBack ? true : false,
		v.canGoForward ? true : false);
}

static void
etaf_wv_sync_focus_state (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return;
	NSWindow *win = wv->webview.window;
	NSResponder *fr = win ? win.firstResponder : nil;
	bool focused = false;
	if (fr) {
		if (fr == wv->webview)
			focused = true;
		else if ([fr isKindOfClass:[NSView class]]
		         && [(NSView *) fr isDescendantOf:wv->webview])
			focused = true;
	}
	if (focused != wv->last_focused) {
		wv->last_focused = focused;
		if (wv->cbs.on_focus_changed)
			wv->cbs.on_focus_changed(wv->cb_ctx, focused);
	}
}

@implementation EtafWKWebView

- (BOOL)etafIsFocusedInWindow
{
	NSWindow *win = self.window;
	if (!win)
		return NO;
	NSResponder *fr = win.firstResponder;
	if (!fr)
		return NO;
	return fr == self
		|| ([fr isKindOfClass:[NSView class]]
		    && [(NSView *) fr isDescendantOf:self]);
}

- (BOOL)etafHasMarkedText
{
	NSResponder *fr = self.window ? self.window.firstResponder : nil;
	if (fr && [fr conformsToProtocol:@protocol(NSTextInputClient)]) {
		if ([(id<NSTextInputClient>) fr hasMarkedText])
			return YES;
	}
	return NO;
}

- (void)etafDetachWindowObserver
{
	if (self.observingWindow && self.observedWindow) {
		@try {
			[self.observedWindow removeObserver:self
			                         forKeyPath:@"firstResponder"
			                            context:kEtafWvKVOContext];
		} @catch (NSException *ex) {
			(void) ex;
		}
	}
	self.observingWindow = NO;
	self.observedWindow = nil;
}

- (void)viewWillMoveToWindow:(NSWindow *)newWindow
{
	[self etafDetachWindowObserver];
	[super viewWillMoveToWindow:newWindow];
}

- (void)viewDidMoveToWindow
{
	[super viewDidMoveToWindow];
	NSWindow *win = self.window;
	if (win && self.owner && !self.owner->destroyed) {
		[win addObserver:self
		      forKeyPath:@"firstResponder"
		         options:NSKeyValueObservingOptionNew
		         context:kEtafWvKVOContext];
		self.observedWindow = win;
		self.observingWindow = YES;
	}
	if (self.owner)
		etaf_wv_sync_focus_state(self.owner);
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context
{
	if (context == kEtafWvKVOContext) {
		if ([keyPath isEqualToString:@"firstResponder"] && self.owner) {
			etaf_wv_sync_focus_state(self.owner);
		}
		return;
	}
	[super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (BOOL)etafHandleEscapeKey:(NSEvent *)ev
{
	if (![self etafIsFocusedInWindow])
		return NO;
	NSEventModifierFlags mods = ev.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
	BOOL has_cmd = (mods & NSEventModifierFlagCommand) != 0;
	BOOL has_ctrl = (mods & NSEventModifierFlagControl) != 0;
	BOOL has_opt = (mods & NSEventModifierFlagOption) != 0;
	BOOL has_shift = (mods & NSEventModifierFlagShift) != 0;

	/* Ctrl+g always escapes back to Emacs immediately. */
	if (has_ctrl && !has_cmd && !has_opt) {
		NSString *ch = [ev.charactersIgnoringModifiers lowercaseString];
		if ([ch isEqualToString:@"g"]) {
			etaf_macos_restore_emacs_focus(self);
			return YES;
		}
	}

	/* Unmodified Esc escapes back to Emacs unless IME is composing text. */
	if (ev.keyCode == 53 && !has_cmd && !has_ctrl && !has_opt && !has_shift) {
		if (![self etafHasMarkedText]) {
			etaf_macos_restore_emacs_focus(self);
			return YES;
		}
	}
	return NO;
}

- (BOOL)performKeyEquivalent:(NSEvent *)ev
{
	if (ev.type == NSEventTypeKeyDown && [self etafIsFocusedInWindow]) {
		if ([self etafHandleEscapeKey:ev])
			return YES;

		NSEventModifierFlags mods = ev.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
		BOOL has_cmd = (mods & NSEventModifierFlagCommand) != 0;
		BOOL has_ctrl = (mods & NSEventModifierFlagControl) != 0;
		BOOL has_opt = (mods & NSEventModifierFlagOption) != 0;
		BOOL has_shift = (mods & NSEventModifierFlagShift) != 0;

		/* Route standard macOS editing chords natively to WKContentView
		   even though Emacs owns the top-level macOS menu bar. */
		if (has_cmd && !has_ctrl && !has_opt) {
			NSString *ch = [ev.charactersIgnoringModifiers lowercaseString];
			SEL act = NULL;
			if ([ch isEqualToString:@"c"] && !has_shift)
				act = @selector(copy:);
			else if ([ch isEqualToString:@"v"] && !has_shift)
				act = @selector(paste:);
			else if ([ch isEqualToString:@"x"] && !has_shift)
				act = @selector(cut:);
			else if ([ch isEqualToString:@"a"] && !has_shift)
				act = @selector(selectAll:);
			else if ([ch isEqualToString:@"z"] && !has_shift)
				act = @selector(undo:);
			else if ([ch isEqualToString:@"z"] && has_shift)
				act = @selector(redo:);

			if (act && [NSApp sendAction:act to:nil from:self])
				return YES;
		}
	}
	return [super performKeyEquivalent:ev];
}

- (void)keyDown:(NSEvent *)ev
{
	if ([self etafHandleEscapeKey:ev])
		return;
	[super keyDown:ev];
}

- (void)cancelOperation:(id)sender
{
	(void) sender;
	if ([self etafIsFocusedInWindow] && ![self etafHasMarkedText]) {
		etaf_macos_restore_emacs_focus(self);
		return;
	}
	[super cancelOperation:sender];
}

@end

/* -------------------------------------------------------------------------
   Navigation / UI / KVO delegate
   ------------------------------------------------------------------------- */

@interface EtafWKDelegate : NSObject <WKNavigationDelegate, WKUIDelegate>
@property (nonatomic, assign) etaf_wv_t *owner;
@end

@implementation EtafWKDelegate

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context
{
	if (context != kEtafWvKVOContext) {
		[super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
		return;
	}
	etaf_wv_t *wv = self.owner;
	if (!wv || wv->destroyed || !wv->webview)
		return;
	if ([keyPath isEqualToString:@"title"]) {
		if (wv->cbs.on_title_changed) {
			const char *t = wv->webview.title ? [wv->webview.title UTF8String] : "";
			wv->cbs.on_title_changed(wv->cb_ctx, t ? t : "");
		}
	} else {
		etaf_wv_emit_nav(wv);
	}
}

- (void)webView:(WKWebView *)webView
decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
	(void) webView;
	NSURL *url = navigationAction.request.URL;
	NSString *scheme = [url.scheme lowercaseString];
	if (!scheme || [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]
	    || [scheme isEqualToString:@"file"] || [scheme isEqualToString:@"about"]
	    || [scheme isEqualToString:@"data"] || [scheme isEqualToString:@"blob"]) {
		decisionHandler(WKNavigationActionPolicyAllow);
		return;
	}
	if (url)
		[[NSWorkspace sharedWorkspace] openURL:url];
	decisionHandler(WKNavigationActionPolicyCancel);
}

- (WKWebView *)webView:(WKWebView *)webView
createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
   forNavigationAction:(WKNavigationAction *)navigationAction
        windowFeatures:(WKWindowFeatures *)windowFeatures
{
	(void) webView; (void) configuration; (void) windowFeatures;
	etaf_wv_t *wv = self.owner;
	if (wv && !wv->destroyed && wv->cbs.on_new_window) {
		NSString *u = navigationAction.request.URL.absoluteString;
		if (u && u.length > 0)
			wv->cbs.on_new_window(wv->cb_ctx, [u UTF8String]);
	}
	return nil;
}

- (void)webView:(WKWebView *)webView
runJavaScriptAlertPanelWithMessage:(NSString *)message
initiatedByFrame:(WKFrameInfo *)frame
completionHandler:(void (^)(void))completionHandler
{
	(void) webView; (void) frame;
	NSAlert *alert = [[NSAlert alloc] init];
	alert.messageText = @"Web Page";
	alert.informativeText = message ?: @"";
	[alert addButtonWithTitle:@"OK"];
	[alert runModal];
	completionHandler();
}

- (void)webView:(WKWebView *)webView
runJavaScriptConfirmPanelWithMessage:(NSString *)message
initiatedByFrame:(WKFrameInfo *)frame
completionHandler:(void (^)(BOOL result))completionHandler
{
	(void) webView; (void) frame;
	NSAlert *alert = [[NSAlert alloc] init];
	alert.messageText = @"Web Page";
	alert.informativeText = message ?: @"";
	[alert addButtonWithTitle:@"OK"];
	[alert addButtonWithTitle:@"Cancel"];
	NSModalResponse resp = [alert runModal];
	completionHandler(resp == NSAlertFirstButtonReturn);
}

- (void)webView:(WKWebView *)webView
runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt
    defaultText:(NSString *)defaultText
initiatedByFrame:(WKFrameInfo *)frame
completionHandler:(void (^)(NSString * _Nullable result))completionHandler
{
	(void) webView; (void) frame;
	NSAlert *alert = [[NSAlert alloc] init];
	alert.messageText = prompt ?: @"Web Page";
	[alert addButtonWithTitle:@"OK"];
	[alert addButtonWithTitle:@"Cancel"];
	NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 280, 24)];
	input.stringValue = defaultText ?: @"";
	alert.accessoryView = input;
	NSModalResponse resp = [alert runModal];
	completionHandler(resp == NSAlertFirstButtonReturn ? input.stringValue : nil);
}

@end

/* -------------------------------------------------------------------------
   Public C backend implementation
   ------------------------------------------------------------------------- */

static NSArray<NSString *> *
etaf_wv_kvo_keys (void)
{
	return @[ @"title", @"URL", @"loading", @"estimatedProgress",
	          @"canGoBack", @"canGoForward" ];
}

bool
etaf_wv_backend_available (void)
{
	return true;
}

const char *
etaf_wv_backend_name (void)
{
	return "wkwebview";
}

etaf_wv_t *
etaf_wv_create (const egfx_raw_window_handle_t *raw,
                const char *profile_dir,
                const etaf_wv_callbacks_t *cbs,
                void *cb_ctx)
{
	if (!raw || raw->platform != EGFX_PLATFORM_MACOS || !raw->handle.macos.ns_view)
		return NULL;
	@autoreleasepool {
		NSView *parent = (__bridge NSView *) raw->handle.macos.ns_view;
		etaf_wv_t *wv = calloc(1, sizeof *wv);
		if (!wv)
			return NULL;
		if (cbs)
			wv->cbs = *cbs;
		wv->cb_ctx = cb_ctx;
		wv->parent_view = parent;

		WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
		cfg.defaultWebpagePreferences.allowsContentJavaScript = YES;
		cfg.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
		if ([cfg.preferences respondsToSelector:@selector(setElementFullscreenEnabled:)]) {
			if (@available(macOS 12.3, *))
				cfg.preferences.elementFullscreenEnabled = YES;
		}
		if (profile_dir && profile_dir[0]) {
			if (@available(macOS 14.0, *)) {
				if ([WKWebsiteDataStore respondsToSelector:@selector(dataStoreForIdentifier:)]) {
					NSUUID *uuid = etaf_uuid_from_profile(profile_dir);
					cfg.websiteDataStore = [WKWebsiteDataStore dataStoreForIdentifier:uuid];
				} else {
					cfg.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
				}
			} else {
				cfg.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
			}
		} else {
			cfg.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
		}

		NSRect bounds = parent.bounds;
		if (bounds.size.width < 1.0 || bounds.size.height < 1.0)
			bounds = NSMakeRect(0, 0, 640, 480);

		EtafWKWebView *view = [[EtafWKWebView alloc] initWithFrame:bounds configuration:cfg];
		view.owner = wv;
		view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
		view.allowsMagnification = YES;
		view.allowsBackForwardNavigationGestures = YES;

		EtafWKDelegate *del = [[EtafWKDelegate alloc] init];
		del.owner = wv;
		view.navigationDelegate = del;
		view.UIDelegate = del;

		for (NSString *k in etaf_wv_kvo_keys()) {
			[view addObserver:del
			       forKeyPath:k
			          options:NSKeyValueObservingOptionNew
			          context:kEtafWvKVOContext];
		}

		wv->webview = view;
		wv->delegate = del;
		[parent addSubview:view];
		return wv;
	}
}

void
etaf_wv_resize (etaf_wv_t *wv, int phys_w, int phys_h, double scale)
{
	(void) phys_w; (void) phys_h; (void) scale;
	if (!wv || wv->destroyed || !wv->webview)
		return;
	@autoreleasepool {
		NSView *parent = wv->parent_view;
		if (parent) {
			NSRect b = parent.bounds;
			if (b.size.width >= 1.0 && b.size.height >= 1.0)
				wv->webview.frame = b;
		}
	}
}

void
etaf_wv_destroy (etaf_wv_t *wv)
{
	if (!wv)
		return;
	wv->destroyed = true;
	@autoreleasepool {
		EtafWKWebView *view = wv->webview;
		EtafWKDelegate *del = wv->delegate;
		if (view) {
			if ([view etafIsFocusedInWindow])
				etaf_macos_restore_emacs_focus(view);
			[view etafDetachWindowObserver];
			if (del) {
				for (NSString *k in etaf_wv_kvo_keys()) {
					@try {
						[view removeObserver:del
						          forKeyPath:k
						             context:kEtafWvKVOContext];
					} @catch (NSException *ex) {
						(void) ex;
					}
				}
			}
			[view stopLoading];
			view.navigationDelegate = nil;
			view.UIDelegate = nil;
			view.owner = NULL;
			[view removeFromSuperview];
		}
		if (del)
			del.owner = NULL;
		wv->webview = nil;
		wv->delegate = nil;
		wv->parent_view = nil;
	}
	free(wv);
}

bool
etaf_wv_load_url (etaf_wv_t *wv, const char *url)
{
	if (!wv || wv->destroyed || !wv->webview || !url || !url[0])
		return false;
	@autoreleasepool {
		NSString *str = [NSString stringWithUTF8String:url];
		NSURL *nsurl = str ? [NSURL URLWithString:str] : nil;
		if (!nsurl && str) {
			NSString *enc = [str stringByAddingPercentEncodingWithAllowedCharacters:
			                 [NSCharacterSet URLFragmentAllowedCharacterSet]];
			if (enc)
				nsurl = [NSURL URLWithString:enc];
		}
		if (!nsurl)
			return false;
		if (nsurl.isFileURL) {
			NSURL *dir = [nsurl URLByDeletingLastPathComponent];
			[wv->webview loadFileURL:nsurl allowingReadAccessToURL:dir ?: nsurl];
		} else {
			NSURLRequest *req = [NSURLRequest requestWithURL:nsurl];
			[wv->webview loadRequest:req];
		}
		return true;
	}
}

bool
etaf_wv_load_html (etaf_wv_t *wv, const char *html, const char *base_url)
{
	if (!wv || wv->destroyed || !wv->webview || !html)
		return false;
	@autoreleasepool {
		NSString *str = [NSString stringWithUTF8String:html];
		if (!str)
			return false;
		NSURL *base = nil;
		if (base_url && base_url[0]) {
			NSString *bs = [NSString stringWithUTF8String:base_url];
			if (bs)
				base = [NSURL URLWithString:bs];
		}
		[wv->webview loadHTMLString:str baseURL:base];
		return true;
	}
}

bool
etaf_wv_go_back (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	@autoreleasepool {
		if (!wv->webview.canGoBack)
			return false;
		[wv->webview goBack];
		return true;
	}
}

bool
etaf_wv_go_forward (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	@autoreleasepool {
		if (!wv->webview.canGoForward)
			return false;
		[wv->webview goForward];
		return true;
	}
}

bool
etaf_wv_reload (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	@autoreleasepool {
		[wv->webview reload];
		return true;
	}
}

bool
etaf_wv_stop (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	@autoreleasepool {
		[wv->webview stopLoading];
		return true;
	}
}

bool
etaf_wv_set_zoom (etaf_wv_t *wv, double zoom)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	if (zoom < 0.25) zoom = 0.25;
	if (zoom > 5.0)  zoom = 5.0;
	@autoreleasepool {
		wv->webview.pageZoom = (CGFloat) zoom;
		return true;
	}
}

double
etaf_wv_get_zoom (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return 1.0;
	@autoreleasepool {
		return (double) wv->webview.pageZoom;
	}
}

static NSString *
etaf_js_result_to_nsstr (id res)
{
	if (!res || res == [NSNull null])
		return @"";
	if ([res isKindOfClass:[NSString class]])
		return (NSString *) res;
	if ([res isKindOfClass:[NSNumber class]])
		return [(NSNumber *) res stringValue];
	if ([NSJSONSerialization isValidJSONObject:res]) {
		NSData *data = [NSJSONSerialization dataWithJSONObject:res options:0 error:nil];
		if (data) {
			NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
			if (s)
				return s;
		}
	}
	return [res description] ?: @"";
}

bool
etaf_wv_eval_js (etaf_wv_t *wv, int64_t req_id, const char *script)
{
	if (!wv || wv->destroyed || !wv->webview || !script)
		return false;
	@autoreleasepool {
		NSString *code = [NSString stringWithUTF8String:script];
		if (!code)
			return false;
		EtafWKDelegate *del = wv->delegate;
		[wv->webview evaluateJavaScript:code completionHandler:^(id result, NSError *error) {
			etaf_wv_t *live = del.owner;
			if (!live || live->destroyed || !live->cbs.on_js_result)
				return;
			if (error) {
				const char *msg = error.localizedDescription
					? [error.localizedDescription UTF8String] : "JavaScript error";
				live->cbs.on_js_result(live->cb_ctx, req_id, false, msg ? msg : "");
			} else {
				NSString *s = etaf_js_result_to_nsstr(result);
				const char *u = [s UTF8String];
				live->cbs.on_js_result(live->cb_ctx, req_id, true, u ? u : "");
			}
		}];
		return true;
	}
}

bool
etaf_wv_find (etaf_wv_t *wv, const char *query, bool backward, bool case_sensitive)
{
	if (!wv || wv->destroyed || !wv->webview || !query)
		return false;
	@autoreleasepool {
		NSString *q = [NSString stringWithUTF8String:query];
		if (!q || q.length == 0)
			return etaf_wv_find_clear(wv);
		EtafWKDelegate *del = wv->delegate;
		if (@available(macOS 11.0, *)) {
			WKFindConfiguration *fc = [[WKFindConfiguration alloc] init];
			fc.backwards = backward ? YES : NO;
			fc.caseSensitive = case_sensitive ? YES : NO;
			fc.wraps = YES;
			[wv->webview findString:q withConfiguration:fc
			      completionHandler:^(WKFindResult *res) {
				etaf_wv_t *live = del.owner;
				if (!live || live->destroyed || !live->cbs.on_find_result)
					return;
				bool found = res && res.matchFound;
				live->cbs.on_find_result(live->cb_ctx, found, found ? 1 : 0);
			}];
			return true;
		}
		return false;
	}
}

bool
etaf_wv_find_clear (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	@autoreleasepool {
		[wv->webview evaluateJavaScript:
		 @"try{var s=window.getSelection();if(s)s.removeAllRanges();}catch(e){}"
		              completionHandler:nil];
		return true;
	}
}

bool
etaf_wv_focus (etaf_wv_t *wv, bool focus_web)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	@autoreleasepool {
		NSWindow *win = wv->webview.window;
		if (!win)
			return false;
		if (focus_web)
			[win makeFirstResponder:wv->webview];
		else
			etaf_macos_restore_emacs_focus(wv->webview);
		etaf_wv_sync_focus_state(wv);
		return true;
	}
}

bool
etaf_wv_is_focused (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	@autoreleasepool {
		return [wv->webview etafIsFocusedInWindow] ? true : false;
	}
}

char *
etaf_wv_copy_url (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return etaf_nsstr_dup(@"");
	@autoreleasepool {
		return etaf_nsstr_dup(wv->webview.URL.absoluteString ?: @"");
	}
}

char *
etaf_wv_copy_title (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return etaf_nsstr_dup(@"");
	@autoreleasepool {
		return etaf_nsstr_dup(wv->webview.title ?: @"");
	}
}

bool
etaf_wv_is_loading (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	@autoreleasepool {
		return wv->webview.isLoading ? true : false;
	}
}

bool
etaf_wv_can_go_back (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	@autoreleasepool {
		return wv->webview.canGoBack ? true : false;
	}
}

bool
etaf_wv_can_go_forward (etaf_wv_t *wv)
{
	if (!wv || wv->destroyed || !wv->webview)
		return false;
	@autoreleasepool {
		return wv->webview.canGoForward ? true : false;
	}
}
