/* egfx_host_macos.m --- Native macOS Metal compositor host for egfx  -*- objc -*-

   Embeds a hardware-accelerated CAMetalLayer inside any Emacs NSWindow
   (including posframe child frames) with zero Emacs source patches and zero
   OpenGL / CGL dependencies:
   - Outer ClipView with masksToBounds, cornerRadius, and CAShapeLayer even-odd
     occlusion hole-punching mask
   - Premultiplied transparent alpha compositing (`opaque = NO') and opacity
   - Explicit Z-order sibling sorting across multiple egfx surfaces in a frame
   - Three-level input routing: pass-through, hybrid (mouse/wheel/pinch without
     stealing keyboard focus), and capture (full keyboard key-down/key-up)
   - Modern AppKit cursor tracking (`NSTrackingCursorUpdate` / `cursorUpdate:`)
   - Demand-driven 0%-idle rendering (`on-demand') and paced continuous timer
     (`vsync') that sleeps automatically when hidden
   - Synchronous offscreen RGBA8 readback via native Metal render target

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "egfx_internal.h"

/* -------------------------------------------------------------------------
   Process-wide Metal device and AppKit helpers
   ------------------------------------------------------------------------- */

static id<MTLDevice>
egfx_macos_mtl_device (void)
{
	static id<MTLDevice> s_dev = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		s_dev = MTLCreateSystemDefaultDevice();
	});
	return s_dev;
}

static uint32_t
egfx_macos_modifiers (NSEventModifierFlags flags)
{
	uint32_t m = 0;
	if (flags & NSEventModifierFlagShift)   m |= EGFX_MOD_SHIFT;
	if (flags & NSEventModifierFlagControl) m |= EGFX_MOD_CTRL;
	if (flags & NSEventModifierFlagOption)  m |= EGFX_MOD_ALT;
	if (flags & NSEventModifierFlagCommand) m |= EGFX_MOD_SUPER;
	return m;
}

static uint32_t
egfx_macos_phase (NSEventPhase p)
{
	if (p & NSEventPhaseBegan)   return EGFX_PHASE_BEGIN;
	if (p & NSEventPhaseChanged) return EGFX_PHASE_CHANGED;
	if (p & (NSEventPhaseEnded | NSEventPhaseCancelled)) return EGFX_PHASE_END;
	return EGFX_PHASE_NONE;
}

static NSCursor *
egfx_macos_cursor_for_kind (int cursor_kind)
{
	switch (cursor_kind) {
	case 1:  return [NSCursor pointingHandCursor];
	case 2:  return [NSCursor IBeamCursor];
	case 3:  return [NSCursor resizeLeftRightCursor];
	case 4:  return [NSCursor resizeUpDownCursor];
	case 5:  return [NSCursor openHandCursor];
	default: return [NSCursor arrowCursor];
	}
}

struct egfx_host {
	egfx_surface_t *surf;
	bool native_container;
	CFTypeRef clip_view_ref;
	CFTypeRef host_view_ref;
	CFTypeRef layer_ref;
	CFTypeRef attached_win;
	dispatch_source_t pace_timer;
	bool timer_running;
	double timer_fps;
	atomic_int destroyed;
	atomic_int visible;
	atomic_int pending_redraw;
	CFTimeInterval last_present_time;
	double last_x, last_y, last_w, last_h, last_scale;
	double last_cx, last_cy, last_cw, last_ch;
	double last_opacity, last_corner;
	int last_z;
	bool last_transparent;
	egfx_pointer_mode_t last_pointer_mode;
	egfx_keyboard_mode_t last_keyboard_mode;
	int last_hole_count;
	egfx_rect_t last_holes[EGFX_MAX_HOLES];
	int cursor_kind;
	bool has_rect;
};

static void
egfx_macos_restore_emacs_focus (NSView *view)
{
	if (!view || !view.window)
		return;
	NSWindow *win = view.window;
	NSResponder *fr = win.firstResponder;
	if (!fr)
		return;
	if (fr != view && !([fr isKindOfClass:[NSView class]]
	                    && [(NSView *) fr isDescendantOf:view]))
		return;
	NSResponder *target = win.contentView;
	id del = win.delegate;
	if ([del isKindOfClass:[NSView class]]
	    && [(NSView *) del isDescendantOf:win.contentView])
		target = (NSResponder *) del;
	[win makeFirstResponder:target];
}

/* -------------------------------------------------------------------------
   Clipping container NSView (handles partial scrolling, corner radius, holes)
   ------------------------------------------------------------------------- */

@interface EgfxClipView : NSView
@property (nonatomic, assign) egfx_host_t *host;
@property (nonatomic, assign) NSInteger zOrder;
@end

@implementation EgfxClipView

- (NSView *)hitTest:(NSPoint)point
{
	egfx_host_t *h = _host;
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return nil;
	if (!atomic_load_explicit(&h->visible, memory_order_acquire))
		return nil;
	if (!h->native_container && h->last_pointer_mode != EGFX_POINTER_CAPTURE)
		return nil;
	/* Pass pointer hits through occlusion holes to underlying Emacs. */
	NSPoint local = [self convertPoint:point fromView:self.superview];
	if (!NSPointInRect(local, self.bounds))
		return nil;
	double ly = self.bounds.size.height - local.y;
	for (int i = 0; i < h->last_hole_count; i++) {
		egfx_rect_t r = h->last_holes[i];
		if (local.x >= r.x && local.x <= r.x + r.w &&
		    ly >= r.y && ly <= r.y + r.h)
			return nil;
	}
	return [super hitTest:point];
}

- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)mouseDownCanMoveWindow { return NO; }

@end

/* -------------------------------------------------------------------------
   Metal Host NSView (layer-backed CAMetalLayer)
   ------------------------------------------------------------------------- */

@interface EgfxHostView : NSView
@property (nonatomic, assign) egfx_host_t *host;
@property (nonatomic, strong) NSTrackingArea *hoverArea;
@end

@implementation EgfxHostView

- (void)updateTrackingAreas
{
	[super updateTrackingAreas];
	if (_hoverArea) {
		[self removeTrackingArea:_hoverArea];
		_hoverArea = nil;
	}
	egfx_host_t *h = _host;
	if (h && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    && h->last_pointer_mode != EGFX_POINTER_PASS_THROUGH) {
		NSTrackingAreaOptions opts =
			NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited
			| NSTrackingCursorUpdate
			| NSTrackingActiveInActiveApp | NSTrackingInVisibleRect;
		_hoverArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
		                                          options:opts
		                                            owner:self
		                                         userInfo:nil];
		[self addTrackingArea:_hoverArea];
	}
}

- (CALayer *)makeBackingLayer
{
	bool transparent = (_host && _host->surf) ? _host->surf->cfg.transparent : false;
	CAMetalLayer *ml = [CAMetalLayer layer];
	ml.device = egfx_macos_mtl_device();
	ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
	ml.framebufferOnly = YES;
	ml.opaque = !transparent;
	ml.backgroundColor = nil;
	ml.maximumDrawableCount = 3;
	if (@available(macOS 10.13, *))
		ml.displaySyncEnabled = NO;
	return ml;
}

- (NSView *)hitTest:(NSPoint)point
{
	egfx_host_t *h = _host;
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return nil;
	if (h->last_pointer_mode != EGFX_POINTER_CAPTURE)
		return nil;
	return [super hitTest:point];
}

- (BOOL)acceptsFirstResponder
{
	egfx_host_t *h = _host;
	return h && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
		&& h->last_keyboard_mode == EGFX_KEYBOARD_RAW;
}

- (BOOL)mouseDownCanMoveWindow { return NO; }

- (void)cursorUpdate:(NSEvent *)ev
{
	(void) ev;
	egfx_host_t *h = _host;
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    || !atomic_load_explicit(&h->visible, memory_order_acquire)
	    || h->last_pointer_mode == EGFX_POINTER_PASS_THROUGH)
		return;
	NSCursor *cur = egfx_macos_cursor_for_kind(h->cursor_kind);
	if (cur)
		[cur set];
}

- (void)egfxEmitPointer:(egfx_event_type_t)type event:(NSEvent *)ev button:(uint32_t)btn
{
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	NSPoint p = [self convertPoint:ev.locationInWindow fromView:nil];
	double lx = p.x;
	double ly = self.bounds.size.height - p.y;
	egfx_input_event_t ie;
	memset(&ie, 0, sizeof ie);
	ie.type = type;
	ie.x = lx;
	ie.y = ly;
	ie.code = btn;
	ie.modifiers = egfx_macos_modifiers(ev.modifierFlags);
	ie.clicks = (type == EGFX_EV_POINTER_DOWN || type == EGFX_EV_POINTER_UP)
		? (uint32_t) ev.clickCount : 0;

	egfx_mutex_lock(&h->surf->mu);
	h->surf->mouse_x = lx;
	h->surf->mouse_y = ly;
	if (type == EGFX_EV_POINTER_DOWN) h->surf->mouse_down = true;
	if (type == EGFX_EV_POINTER_UP)   h->surf->mouse_down = false;
	egfx_mutex_unlock(&h->surf->mu);

	egfx_surface_push_event(h->surf, &ie);
}

- (void)mouseDown:(NSEvent *)ev
{
	if (_host && _host->last_keyboard_mode == EGFX_KEYBOARD_RAW && self.window)
		[self.window makeFirstResponder:self];
	[self egfxEmitPointer:EGFX_EV_POINTER_DOWN event:ev button:1];
}

- (void)mouseUp:(NSEvent *)ev
{
	[self egfxEmitPointer:EGFX_EV_POINTER_UP event:ev button:1];
}

- (void)rightMouseDown:(NSEvent *)ev
{
	[self egfxEmitPointer:EGFX_EV_POINTER_DOWN event:ev button:3];
}

- (void)rightMouseUp:(NSEvent *)ev
{
	[self egfxEmitPointer:EGFX_EV_POINTER_UP event:ev button:3];
}

- (void)mouseDragged:(NSEvent *)ev
{
	[self egfxEmitPointer:EGFX_EV_POINTER_MOVE event:ev button:1];
}

- (void)mouseMoved:(NSEvent *)ev
{
	[self egfxEmitPointer:EGFX_EV_POINTER_MOVE event:ev button:0];
}

- (void)mouseExited:(NSEvent *)ev
{
	[self egfxEmitPointer:EGFX_EV_POINTER_LEAVE event:ev button:0];
}

- (void)scrollWheel:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	NSPoint p = [self convertPoint:ev.locationInWindow fromView:nil];
	egfx_input_event_t ie;
	memset(&ie, 0, sizeof ie);
	ie.type = EGFX_EV_WHEEL;
	ie.x = p.x;
	ie.y = self.bounds.size.height - p.y;
	ie.dx = ev.scrollingDeltaX;
	ie.dy = ev.scrollingDeltaY;
	ie.modifiers = egfx_macos_modifiers(ev.modifierFlags);
	ie.phase = egfx_macos_phase(ev.phase);
	egfx_surface_push_event(h->surf, &ie);
}

- (void)magnifyWithEvent:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	NSPoint p = [self convertPoint:ev.locationInWindow fromView:nil];
	egfx_input_event_t ie;
	memset(&ie, 0, sizeof ie);
	ie.type = EGFX_EV_PINCH;
	ie.x = p.x;
	ie.y = self.bounds.size.height - p.y;
	ie.dx = 1.0 + ev.magnification;
	ie.dy = ev.magnification;
	ie.modifiers = egfx_macos_modifiers(ev.modifierFlags);
	ie.phase = egfx_macos_phase(ev.phase);
	egfx_surface_push_event(h->surf, &ie);
}

- (void)egfxEmitKey:(egfx_event_type_t)type event:(NSEvent *)ev
{
	egfx_host_t *h = _host;
	if (!h || !h->surf || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	egfx_input_event_t ie;
	memset(&ie, 0, sizeof ie);
	ie.type = type;
	ie.code = (uint32_t) ev.keyCode;
	ie.modifiers = egfx_macos_modifiers(ev.modifierFlags);
	ie.clicks = (type == EGFX_EV_KEY_DOWN && ev.isARepeat) ? 1u : 0u;
	NSString *chars = ev.charactersIgnoringModifiers;
	if (chars && chars.length > 0) {
		const char *utf8 = [chars UTF8String];
		if (utf8)
			strncpy(ie.key_utf8, utf8, sizeof(ie.key_utf8) - 1);
	}
	egfx_surface_push_event(h->surf, &ie);
}

- (void)keyDown:(NSEvent *)ev
{
	[self egfxEmitKey:EGFX_EV_KEY_DOWN event:ev];
	/* Escape without modifiers yields keyboard focus back to Emacs so users
	   are never trapped inside a `capture' surface. */
	if (ev.keyCode == 53 && egfx_macos_modifiers(ev.modifierFlags) == 0 && self.window)
		egfx_macos_restore_emacs_focus(self);
}

- (void)keyUp:(NSEvent *)ev
{
	[self egfxEmitKey:EGFX_EV_KEY_UP event:ev];
}

@end

/* -------------------------------------------------------------------------
   Metal draw helper, window lookup, Z-order sorting, hole mask, timer
   ------------------------------------------------------------------------- */

static void
egfx_macos_present_visible (egfx_host_t *h)
{
	if (!h || !h->surf
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	@autoreleasepool {
		CAMetalLayer *ml = (__bridge CAMetalLayer *) h->layer_ref;
		if (!ml)
			return;
		CGSize sz = ml.bounds.size;
		if (sz.width < 1.0 || sz.height < 1.0) {
			sz.width = (CGFloat) h->last_w;
			sz.height = (CGFloat) h->last_h;
		}
		CGFloat s = ml.contentsScale > 0.0
			? ml.contentsScale
			: (CGFloat) (h->last_scale > 0.0 ? h->last_scale : 1.0);
		int pw = (int) llround(sz.width * s);
		int ph = (int) llround(sz.height * s);
		if (pw <= 0 || ph <= 0)
			return;
		if ((int) llround(ml.drawableSize.width) != pw
		    || (int) llround(ml.drawableSize.height) != ph)
			ml.drawableSize = CGSizeMake((CGFloat) pw, (CGFloat) ph);

		egfx_mutex_lock(&h->surf->mu);
		h->surf->phys_w = pw;
		h->surf->phys_h = ph;
		h->surf->scale = (double) s;
		egfx_mutex_unlock(&h->surf->mu);

		if (egfx_core_render_surface(h->surf, pw, ph)) {
			h->last_present_time = CACurrentMediaTime();
			atomic_fetch_add_explicit(&h->surf->frames, 1, memory_order_relaxed);
		}
	}
}

static NSWindow *
egfx_macos_find_window (const char *title_hint,
                        double outer_left, double outer_top,
                        double content_w, double content_h,
                        bool is_child)
{
	if (!NSApp)
		return nil;
	NSArray<NSWindow *> *wins = [NSApp windows];
	if (!wins || wins.count == 0)
		return nil;

	NSScreen *primary = [[NSScreen screens] firstObject];
	CGFloat primary_h = primary ? primary.frame.size.height : 0.0;
	NSString *hint = (title_hint && title_hint[0])
		? [NSString stringWithUTF8String:title_hint] : nil;

	NSWindow *best = nil;
	double best_score = 1e18;
	for (NSWindow *w in wins) {
		if (!w || !w.contentView)
			continue;
		bool w_child = (w.parentWindow != nil);
		if (w_child != is_child)
			continue;
		if (!w.isVisible && !w.isMiniaturized)
			continue;
		NSRect wf = w.frame;
		NSSize cv = w.contentView.bounds.size;
		if (cv.width < 16.0 || cv.height < 16.0)
			continue;

		double win_left = wf.origin.x;
		double win_top = primary_h > 0.0
			? (primary_h - (wf.origin.y + wf.size.height))
			: wf.origin.y;
		double score = fabs(cv.width - content_w) * 2.0
			+ fabs(cv.height - content_h) * 2.0
			+ fabs(win_left - outer_left)
			+ fabs(win_top - outer_top);
		if (hint && w.title && [w.title isEqualToString:hint])
			score -= 1000.0;
		if (w.isKeyWindow)
			score -= 5.0;
		if (score < best_score) {
			best_score = score;
			best = w;
		}
	}
	if (!best && !is_child)
		best = [NSApp keyWindow] ?: [wins firstObject];
	return best;
}

static NSComparisonResult
egfx_macos_z_cmp (__kindof NSView *a, __kindof NSView *b, void *ctx)
{
	(void) ctx;
	bool a_egfx = [a isKindOfClass:[EgfxClipView class]];
	bool b_egfx = [b isKindOfClass:[EgfxClipView class]];
	if (!a_egfx && !b_egfx) return NSOrderedSame;
	if (!a_egfx && b_egfx)  return NSOrderedAscending;
	if (a_egfx && !b_egfx)  return NSOrderedDescending;
	NSInteger za = ((EgfxClipView *) a).zOrder;
	NSInteger zb = ((EgfxClipView *) b).zOrder;
	if (za < zb) return NSOrderedAscending;
	if (za > zb) return NSOrderedDescending;
	return NSOrderedSame;
}

static void
egfx_macos_sort_z_order (NSView *cv)
{
	if (!cv)
		return;
	[cv sortSubviewsUsingFunction:egfx_macos_z_cmp context:NULL];
}

static void
egfx_macos_apply_hole_mask (EgfxClipView *clip_view, double vw, double vh,
                            const egfx_rect_t *holes, int hole_count)
{
	if (!clip_view || !clip_view.layer)
		return;
	if (hole_count <= 0) {
		clip_view.layer.mask = nil;
		return;
	}
	CGMutablePathRef path = CGPathCreateMutable();
	CGPathAddRect(path, NULL, CGRectMake(0, 0, (CGFloat) vw, (CGFloat) vh));
	for (int i = 0; i < hole_count; i++) {
		double hy = vh - holes[i].y - holes[i].h;
		CGPathAddRect(path, NULL, CGRectMake((CGFloat) holes[i].x, (CGFloat) hy,
		                                     (CGFloat) holes[i].w, (CGFloat) holes[i].h));
	}
	CAShapeLayer *mask = [CAShapeLayer layer];
	mask.fillRule = kCAFillRuleEvenOdd;
	mask.path = path;
	CGPathRelease(path);
	clip_view.layer.mask = mask;
}

static void
egfx_macos_stop_timer (egfx_host_t *h)
{
	if (h && h->pace_timer) {
		dispatch_source_cancel(h->pace_timer);
		h->pace_timer = nil;
		h->timer_running = false;
	}
}

static void
egfx_macos_update_timer (egfx_host_t *h, bool want_vis, egfx_pacing_t pacing, double max_fps)
{
	bool need_timer = want_vis && (pacing == EGFX_PACING_VSYNC);
	double fps = (max_fps > 0.0 && max_fps <= 240.0) ? max_fps : 60.0;
	if (!need_timer) {
		egfx_macos_stop_timer(h);
		return;
	}
	if (h->timer_running && fabs(h->timer_fps - fps) < 0.5)
		return;
	egfx_macos_stop_timer(h);

	egfx_surface_t *surf = h->surf;
	egfx_surface_retain(surf);
	uint64_t interval_ns = (uint64_t) llround(1e9 / fps);
	dispatch_source_t timer = dispatch_source_create(
		DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0),
	                          interval_ns, interval_ns / 8);
	dispatch_source_set_event_handler(timer, ^{
		if (atomic_load_explicit(&h->destroyed, memory_order_acquire))
			return;
		if (!atomic_load_explicit(&h->visible, memory_order_acquire))
			return;
		if (!egfx_core_needs_redraw(h->surf))
			return;
		egfx_macos_present_visible(h);
	});
	dispatch_source_set_cancel_handler(timer, ^{
		egfx_surface_release(surf);
	});
	h->pace_timer = timer;
	h->timer_running = true;
	h->timer_fps = fps;
	dispatch_resume(timer);
}

static void
egfx_macos_init_clip_view (EgfxClipView *clip_view, egfx_host_t *h,
                           const egfx_surface_t *surf)
{
	clip_view.host = h;
	clip_view.zOrder = surf->cfg.z_index;
	clip_view.autoresizingMask = NSViewNotSizable;
	clip_view.wantsLayer = YES;
	if (@available(macOS 14.0, *))
		clip_view.clipsToBounds = YES;
	if (clip_view.layer)
		clip_view.layer.masksToBounds = YES;
	clip_view.hidden = YES;
}

/* -------------------------------------------------------------------------
   Public platform host entry points
   ------------------------------------------------------------------------- */

void
egfx_host_get_caps (egfx_platform_caps_t *out)
{
	if (!out)
		return;
	out->platform = EGFX_PLATFORM_MACOS;
	out->platform_name = "darwin";
	out->display_name = "cocoa";
	out->gpu_api_name = "metal";
	out->supports_transparent = true;
	out->supports_region_mask = true;
	out->supports_gestures = true;
	out->supports_capture_keys = true;
}

bool
egfx_host_platform_available (void)
{
	@autoreleasepool {
		if (!egfx_macos_mtl_device() || !NSApp)
			return false;
		NSArray<NSWindow *> *wins = [NSApp windows];
		return wins && wins.count > 0;
	}
}

bool
egfx_host_native_container_available (void)
{
	@autoreleasepool {
		if (!NSApp)
			return false;
		NSArray<NSWindow *> *wins = [NSApp windows];
		return wins && wins.count > 0;
	}
}

static bool
egfx_macos_init_container (egfx_host_t *h, egfx_surface_t *surf)
{
	EgfxClipView *clip_view = [[EgfxClipView alloc] initWithFrame:NSZeroRect];
	egfx_macos_init_clip_view(clip_view, h, surf);
	h->clip_view_ref = CFBridgingRetain(clip_view);

	egfx_gpu_desc_t gpu_desc;
	memset(&gpu_desc, 0, sizeof gpu_desc);
	gpu_desc.api = EGFX_GPU_NONE;
	surf->gpu_desc = gpu_desc;
	surf->gpu_ready = true;

	if (surf->vtable && surf->vtable->create) {
		void *user = surf->vtable->create(
			surf, egfx_get_host_api(), &gpu_desc, surf->init_args);
		if (!user)
			return false;
		surf->provider_user = user;
	}
	return true;
}

static bool
egfx_macos_init_metal (egfx_host_t *h, egfx_surface_t *surf)
{
	id<MTLDevice> dev = egfx_macos_mtl_device();
	if (!dev)
		return false;

	EgfxClipView *clip_view = [[EgfxClipView alloc] initWithFrame:NSZeroRect];
	egfx_macos_init_clip_view(clip_view, h, surf);

	EgfxHostView *view = [[EgfxHostView alloc] initWithFrame:NSZeroRect];
	view.host = h;
	view.autoresizingMask = NSViewNotSizable;
	view.wantsLayer = YES;
	CALayer *layer = view.layer;
	if (!layer || ![layer isKindOfClass:[CAMetalLayer class]]) {
		view.host = NULL;
		clip_view.host = NULL;
		return false;
	}

	egfx_gpu_desc_t gpu_desc;
	memset(&gpu_desc, 0, sizeof gpu_desc);
	gpu_desc.api = EGFX_GPU_METAL;
	gpu_desc.metal_device = (__bridge void *) dev;
	gpu_desc.metal_layer = (__bridge void *) layer;

	void *user = NULL;
	if (surf->vtable && surf->vtable->create) {
		user = surf->vtable->create(
			surf, egfx_get_host_api(), &gpu_desc, surf->init_args);
		if (!user) {
			view.host = NULL;
			clip_view.host = NULL;
			return false;
		}
	}

	[clip_view addSubview:view];
	surf->gpu_desc = gpu_desc;
	surf->provider_user = user;
	surf->gpu_ready = true;
	h->clip_view_ref = CFBridgingRetain(clip_view);
	h->host_view_ref = CFBridgingRetain(view);
	h->layer_ref = CFBridgingRetain(layer);
	return true;
}

egfx_host_t *
egfx_host_create (egfx_surface_t *surf)
{
	if (!surf)
		return NULL;
	@autoreleasepool {
		egfx_host_t *h = calloc(1, sizeof *h);
		if (!h)
			return NULL;
		h->surf = surf;
		h->native_container = surf->native_container;
		surf->host = h;
		atomic_init(&h->destroyed, 0);
		atomic_init(&h->visible, 0);
		atomic_init(&h->pending_redraw, 0);
		h->last_opacity = -1.0;
		h->last_corner = -1.0;
		h->last_z = surf->cfg.z_index;
		h->last_transparent = surf->cfg.transparent;
		h->last_pointer_mode = surf->cfg.pointer_mode;
		h->last_keyboard_mode = surf->cfg.keyboard_mode;

		bool ok = h->native_container
			? egfx_macos_init_container(h, surf)
			: egfx_macos_init_metal(h, surf);
		if (!ok) {
			surf->host = NULL;
			egfx_host_destroy(h);
			return NULL;
		}
		return h;
	}
}

bool
egfx_host_configure (egfx_host_t *h,
                     uint64_t window_id,
                     const char *title_hint,
                     double outer_left, double outer_top,
                     double content_w, double content_h,
                     bool is_child,
                     const egfx_surface_config_t *cfg)
{
	(void) window_id;
	if (!h || !cfg || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	@autoreleasepool {
		EgfxClipView *clip_view = (__bridge EgfxClipView *) h->clip_view_ref;
		EgfxHostView *view = (__bridge EgfxHostView *) h->host_view_ref;
		CAMetalLayer *ml = (__bridge CAMetalLayer *) h->layer_ref;
		if (!clip_view || (!h->native_container && (!view || !ml)))
			return false;

		double x = cfg->x, y = cfg->y, w = cfg->w, hh = cfg->h;
		double cx = (cfg->clip_w > 0.0 && cfg->clip_h > 0.0) ? cfg->clip_x : x;
		double cy = (cfg->clip_w > 0.0 && cfg->clip_h > 0.0) ? cfg->clip_y : y;
		double cw = (cfg->clip_w > 0.0 && cfg->clip_h > 0.0) ? cfg->clip_w : w;
		double ch_clip = (cfg->clip_w > 0.0 && cfg->clip_h > 0.0) ? cfg->clip_h : hh;

		double vx1 = fmax(x, cx);
		double vy1 = fmax(y, cy);
		double vx2 = fmin(x + w, cx + cw);
		double vy2 = fmin(y + hh, cy + ch_clip);
		double vw = vx2 - vx1;
		double vh = vy2 - vy1;

		bool want_vis = cfg->visible && w >= 1.0 && hh >= 1.0 && vw >= 1.0 && vh >= 1.0;
		bool prev_vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;

		bool ptr_changed = (h->last_pointer_mode != cfg->pointer_mode);
		h->last_pointer_mode = cfg->pointer_mode;
		h->last_keyboard_mode = cfg->keyboard_mode;
		if (ptr_changed && view)
			[view updateTrackingAreas];
		if (!h->native_container)
			egfx_macos_update_timer(h, want_vis, cfg->pacing, cfg->max_fps);

		if (!want_vis) {
			atomic_store_explicit(&h->visible, 0, memory_order_release);
			egfx_macos_restore_emacs_focus(clip_view);
			if (!clip_view.isHidden) {
				[CATransaction begin];
				[CATransaction setDisableActions:YES];
				clip_view.hidden = YES;
				[CATransaction commit];
				[CATransaction flush];
			}
			return true;
		}

		NSWindow *win = egfx_macos_find_window(
			title_hint, outer_left, outer_top, content_w, content_h, is_child);
		if (!win || !win.contentView) {
			atomic_store_explicit(&h->visible, 0, memory_order_release);
			if (!clip_view.isHidden) {
				[CATransaction begin];
				[CATransaction setDisableActions:YES];
				clip_view.hidden = YES;
				[CATransaction commit];
			}
			return false;
		}

		NSView *cv = win.contentView;
		CGFloat cv_h = cv.bounds.size.height;
		CGFloat clip_ay = [cv isFlipped] ? (CGFloat) vy1 : (cv_h - (CGFloat) vy1 - (CGFloat) vh);
		double rel_x = x - vx1;
		double rel_y = vh - (y - vy1) - hh;
		CGFloat scale = win.backingScaleFactor > 0.0 ? win.backingScaleFactor : 1.0;

		bool win_changed = (h->attached_win != (__bridge CFTypeRef) win)
			|| (clip_view.superview != cv);
		bool z_changed = win_changed || (h->last_z != cfg->z_index);
		bool pos_changed = !h->has_rect
			|| fabs(h->last_x - rel_x) > 0.25 || fabs(h->last_y - rel_y) > 0.25
			|| fabs(h->last_cx - vx1) > 0.25 || fabs(h->last_cy - clip_ay) > 0.25
			|| fabs(h->last_cw - vw) > 0.25 || fabs(h->last_ch - vh) > 0.25;
		bool size_changed = !h->has_rect
			|| fabs(h->last_w - w) > 0.25 || fabs(h->last_h - hh) > 0.25
			|| fabs(h->last_scale - scale) > 0.01;
		bool style_changed = (h->last_transparent != cfg->transparent)
			|| fabs(h->last_opacity - cfg->opacity) > 0.005
			|| fabs(h->last_corner - cfg->corner_radius) > 0.25;
		bool holes_changed = (h->last_hole_count != cfg->hole_count)
			|| (cfg->hole_count > 0 &&
			    memcmp(h->last_holes, cfg->holes,
			           (size_t) cfg->hole_count * sizeof(egfx_rect_t)) != 0);
		bool needs_redraw = win_changed || size_changed || style_changed || !prev_vis || clip_view.isHidden;

		atomic_store_explicit(&h->visible, 1, memory_order_release);

		if (needs_redraw || pos_changed || z_changed || holes_changed) {
			[CATransaction begin];
			[CATransaction setDisableActions:YES];
			if (win_changed) {
				if (clip_view.superview)
					[clip_view removeFromSuperview];
				[cv addSubview:clip_view positioned:NSWindowAbove relativeTo:nil];
				h->attached_win = (__bridge CFTypeRef) win;
			}
			if (z_changed) {
				clip_view.zOrder = cfg->z_index;
				egfx_macos_sort_z_order(cv);
				h->last_z = cfg->z_index;
			}
			clip_view.frame = NSMakeRect((CGFloat) vx1, clip_ay, (CGFloat) vw, (CGFloat) vh);
			clip_view.alphaValue = (CGFloat) fmax(0.0, fmin(1.0, cfg->opacity));
			if (clip_view.layer) {
				clip_view.layer.masksToBounds = YES;
				clip_view.layer.cornerRadius = (CGFloat) fmax(0.0, cfg->corner_radius);
			}
			if (view)
				view.frame = NSMakeRect((CGFloat) rel_x, (CGFloat) rel_y, (CGFloat) w, (CGFloat) hh);
			if (ml && (win_changed || size_changed || style_changed)) {
				ml.contentsScale = scale;
				ml.opaque = !cfg->transparent;
				ml.drawableSize = CGSizeMake(
					(CGFloat) llround(w * scale),
					(CGFloat) llround(hh * scale));
				if (win.colorSpace && win.colorSpace.CGColorSpace)
					ml.colorspace = win.colorSpace.CGColorSpace;
			}
			if (holes_changed || pos_changed || size_changed) {
				h->last_hole_count = cfg->hole_count;
				if (cfg->hole_count > 0)
					memcpy(h->last_holes, cfg->holes,
					       (size_t) cfg->hole_count * sizeof(egfx_rect_t));
				egfx_macos_apply_hole_mask(clip_view, vw, vh, cfg->holes, cfg->hole_count);
			}
			if (clip_view.isHidden)
				clip_view.hidden = NO;
			[CATransaction commit];

			h->last_x = rel_x; h->last_y = rel_y;
			h->last_w = w;     h->last_h = hh;
			h->last_scale = scale;
			h->last_cx = vx1;  h->last_cy = clip_ay;
			h->last_cw = vw;   h->last_ch = vh;
			h->last_transparent = cfg->transparent;
			h->last_opacity = cfg->opacity;
			h->last_corner = cfg->corner_radius;
			h->has_rect = true;

			if (h->surf && (size_changed || (h->native_container && (win_changed || !prev_vis)))) {
				int pw = (int) llround(w * scale);
				int ph = (int) llround(hh * scale);
				egfx_mutex_lock(&h->surf->mu);
				h->surf->phys_w = pw;
				h->surf->phys_h = ph;
				h->surf->scale = (double) scale;
				egfx_mutex_unlock(&h->surf->mu);
				egfx_core_resize_surface(h->surf, pw, ph, (double) scale);
			}

			if (!h->native_container && needs_redraw)
				egfx_macos_present_visible(h);
		}
		return true;
	}
}

static void
egfx_macos_drain_hidden (egfx_host_t *h)
{
	if (!h || !h->surf
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	if (!h->surf->vtable || !h->surf->vtable->render || !h->surf->provider_user)
		return;
	@autoreleasepool {
		h->surf->vtable->render(h->surf->provider_user, 0, 0, false);
	}
}

void
egfx_host_request_redraw (egfx_host_t *h)
{
	if (!h || h->native_container
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	@autoreleasepool {
		if ([NSThread isMainThread]) {
			if (atomic_load_explicit(&h->visible, memory_order_acquire)) {
				/* Present immediately on normal interactive cadences; coalesce
				   rapid sub-4ms bursts onto the main runloop so tight Lisp loops
				   never stall waiting on CAMetalLayer's 3-drawable WindowServer
				   swapchain recycle. */
				if ((CACurrentMediaTime() - h->last_present_time) >= 0.004) {
					egfx_macos_present_visible(h);
					return;
				}
			} else {
				egfx_macos_drain_hidden(h);
				return;
			}
		}
		if (atomic_exchange_explicit(&h->pending_redraw, 1, memory_order_acq_rel) != 0)
			return;
		egfx_surface_t *surf = h->surf;
		egfx_surface_retain(surf);
		dispatch_async(dispatch_get_main_queue(), ^{
			if (!atomic_load_explicit(&surf->destroyed, memory_order_acquire)
			    && surf->host == h
			    && !atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
				atomic_store_explicit(&h->pending_redraw, 0, memory_order_release);
				if (atomic_load_explicit(&h->visible, memory_order_acquire))
					egfx_macos_present_visible(h);
				else
					egfx_macos_drain_hidden(h);
			}
			egfx_surface_release(surf);
		});
	}
}

void
egfx_host_set_cursor (egfx_host_t *h, int cursor_kind)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	if (h->cursor_kind == cursor_kind)
		return;
	h->cursor_kind = cursor_kind;
	@autoreleasepool {
		if (!atomic_load_explicit(&h->visible, memory_order_acquire)
		    || h->last_pointer_mode == EGFX_POINTER_PASS_THROUGH)
			return;
		EgfxHostView *view = (__bridge EgfxHostView *) h->host_view_ref;
		if (!view || !view.window)
			return;
		NSPoint loc = [view convertPoint:view.window.mouseLocationOutsideOfEventStream
		                        fromView:nil];
		if (NSPointInRect(loc, view.bounds)) {
			NSCursor *cur = egfx_macos_cursor_for_kind(cursor_kind);
			if (cur)
				[cur set];
		}
	}
}

bool
egfx_host_run_on_gpu (egfx_host_t *h, bool (*fn)(void *ctx), void *ctx)
{
	if (!h || !fn || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	if ([NSThread isMainThread]) {
		@autoreleasepool {
			return fn(ctx);
		}
	}
	__block bool ok = false;
	dispatch_sync(dispatch_get_main_queue(), ^{
		@autoreleasepool {
			ok = fn(ctx);
		}
	});
	return ok;
}

bool
egfx_host_grab_rgba (egfx_host_t *h, int w, int h_px, uint8_t *dst_rgba)
{
	if (!h || !h->surf || !dst_rgba || w <= 0 || h_px <= 0
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	@autoreleasepool {
		return egfx_core_grab_rgba(h->surf, w, h_px, dst_rgba);
	}
}

bool
egfx_host_get_raw_handle (egfx_host_t *h, egfx_raw_window_handle_t *out)
{
	if (!h || !out || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	memset(out, 0, sizeof *out);
	out->platform = EGFX_PLATFORM_MACOS;
	out->handle.macos.ns_view = h->native_container
		? (void *) h->clip_view_ref
		: (void *) h->host_view_ref;
	out->handle.macos.ca_layer = (void *) h->layer_ref;
	return true;
}

void
egfx_host_destroy (egfx_host_t *h)
{
	if (!h)
		return;
	if (atomic_exchange_explicit(&h->destroyed, 1, memory_order_acq_rel) != 0)
		return;
	atomic_store_explicit(&h->visible, 0, memory_order_release);
	egfx_macos_stop_timer(h);

	@autoreleasepool {
		EgfxClipView *clip_view = (__bridge EgfxClipView *) h->clip_view_ref;
		if (clip_view)
			egfx_macos_restore_emacs_focus(clip_view);
		if (h->surf) {
			if (h->surf->vtable && h->surf->vtable->destroy && h->surf->provider_user) {
				h->surf->vtable->destroy(h->surf->provider_user);
				h->surf->provider_user = NULL;
			}
			egfx_core_destroy_blitter(h->surf);
		}

		EgfxHostView *view = (__bridge EgfxHostView *) h->host_view_ref;
		if (view)
			view.host = NULL;
		if (clip_view)
			clip_view.host = NULL;

		if (clip_view || view) {
			[CATransaction begin];
			[CATransaction setDisableActions:YES];
			if (clip_view) {
				clip_view.hidden = YES;
				[clip_view removeFromSuperview];
			}
			if (view) {
				view.hidden = YES;
				[view removeFromSuperview];
			}
			[CATransaction commit];
			[CATransaction flush];
		}

		if (h->layer_ref)     { CFRelease(h->layer_ref);     h->layer_ref = NULL; }
		if (h->host_view_ref) { CFRelease(h->host_view_ref); h->host_view_ref = NULL; }
		if (h->clip_view_ref) { CFRelease(h->clip_view_ref); h->clip_view_ref = NULL; }
		h->attached_win = NULL;
	}
	free(h);
}
