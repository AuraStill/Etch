#import <CoreGraphics/CoreGraphics.h>
#import <AppKit/AppKit.h>
#include "EtchNativeSupport.h"

// A pin must remain a normal, focusable window even after the editor closes.
void etch_configure_floating(void *native_view, bool compact) {
  if (!NSThread.isMainThread) return;
  NSView *view = (__bridge NSView *)native_view;
  NSWindow *window = view.window;
  if (compact) {
    // The HUD supplies its own header and close action. Avoid a second
    // AppKit title bar. With accessibility active the titled HUD retained a
    // GPUIView and Metal renderer after each close on macOS 27.
    window.styleMask = NSWindowStyleMaskBorderless;
    window.hasShadow = YES;
  }
  window.hidesOnDeactivate = NO;
  window.level = NSFloatingWindowLevel;
  window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                              NSWindowCollectionBehaviorFullScreenAuxiliary;
}

bool etch_filters_own_windows(void) {
  if (@available(macOS 15.2, *)) return true;
  return false;
}

// Ownership moves from Rust to NSData. Cocoa can keep this data after the
// editor closes. The deallocator always returns it to the original allocator.
typedef struct {
  uint8_t *data;
  size_t length;
  size_t capacity;
} EtchOwnedBytes;
typedef void (*EtchReleaseBytes)(EtchOwnedBytes);
static NSData *etch_take_data(EtchOwnedBytes bytes, EtchReleaseBytes releaseBytes) {
  return [[NSData alloc] initWithBytesNoCopy:bytes.data length:bytes.length
                                deallocator:^(__unused void *data, __unused NSUInteger size) {
    releaseBytes(bytes);
  }];
}

bool etch_publish_image(EtchOwnedBytes png, EtchOwnedBytes tiff,
                        EtchReleaseBytes releaseBytes, bool isolated) {
  @autoreleasepool {
    NSData *p = etch_take_data(png, releaseBytes);
    NSData *t = etch_take_data(tiff, releaseBytes);
    __block BOOL success = NO;
    void (^publish)(void) = ^{
      NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
      if (![item setData:p forType:NSPasteboardTypePNG] ||
          ![item setData:t forType:NSPasteboardTypeTIFF]) return;
      NSPasteboard *board = isolated ? NSPasteboard.pasteboardWithUniqueName : NSPasteboard.generalPasteboard;
      [board clearContents];
      success = [board writeObjects:@[item]];
      if (isolated) {
        success = success && [[board dataForType:NSPasteboardTypePNG] isEqualToData:p] &&
                  [[board dataForType:NSPasteboardTypeTIFF] isEqualToData:t];
        [board releaseGlobally];
      }
    };
    if (isolated || NSThread.isMainThread) publish();
    else dispatch_sync(dispatch_get_main_queue(), publish);
    return success;
  }
}

// Status item actions only enqueue lightweight commands for GPUI.
typedef void (*EtchMenuCallback)(int32_t);
@interface EtchPreviewMenu : NSObject
@property(nonatomic, assign) EtchMenuCallback callback;
@property(nonatomic, strong) NSStatusItem *item;
@end

@implementation EtchPreviewMenu
- (void)invoke:(NSMenuItem *)sender {
  self.callback((int32_t)sender.tag);
}
@end

void etch_preview_menu(EtchMenuCallback callback) {
  static EtchPreviewMenu *owner = nil;
  if (owner || !NSThread.isMainThread) return;
  owner = [EtchPreviewMenu new];
  owner.callback = callback;
  owner.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
  owner.item.button.image = [NSImage imageWithSystemSymbolName:@"viewfinder" accessibilityDescription:@"Etch 截图"];
  owner.item.button.toolTip = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: @"Etch";
  NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Etch"];
  for (NSString *name in @[@"框选截图", @"延迟 3 秒截图", @"显示 Etch"]) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:name action:@selector(invoke:) keyEquivalent:@""];
    item.target = owner;
    item.tag = menu.numberOfItems;
    [menu addItem:item];
  }
  owner.item.menu = menu;
}

int32_t etch_focus_owner(void) {
  NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
  return !app || app.processIdentifier == NSProcessInfo.processInfo.processIdentifier ? 0 : app.processIdentifier;
}

void etch_focus_restore(int32_t pid) {
  if (pid > 0 && NSApp.isActive) {
    [[NSRunningApplication runningApplicationWithProcessIdentifier:pid]
       activateWithOptions:NSApplicationActivateIgnoringOtherApps];
  }
}

// NSScreen uses bottom-left coordinates. CGDisplayBounds for capture below
// uses top-left coordinates. Keep the display identifier as the only join key.
bool etch_configure_overlay(void *native_view, uint32_t display) {
  if (!NSThread.isMainThread) return false;
  NSWindow *window = ((__bridge NSView *)native_view).window;
  for (NSScreen *screen in NSScreen.screens) {
    if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] != display) continue;
    window.styleMask = NSWindowStyleMaskBorderless;
    window.hasShadow = NO;
    window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorFullScreenAuxiliary;
    window.level = NSMainMenuWindowLevel + 2;
    [window setFrame:screen.frame display:NO];
    return window != nil;
  }
  return false;
}

uint32_t etch_active_screens(uint32_t *ids, uint32_t capacity, uint32_t *pointer) {
  uint32_t count = 0;
  if (CGGetActiveDisplayList(capacity, ids, &count) != kCGErrorSuccess || !count) return 0;
  *pointer = CGMainDisplayID();
  CGEventRef event = CGEventCreate(NULL);
  if (event) {
    CGPoint position = CGEventGetLocation(event);
    CFRelease(event);
    for (uint32_t i=0; i<count; ++i) {
      if (CGRectContainsPoint(CGDisplayBounds(ids[i]),position)) {
        *pointer=ids[i];
        break;
      }
    }
  }
  return count;
}

// Called only on an explicit capture request. No permission prompt at startup.
int32_t etch_capture_display(uint32_t display, EtchCaptureResult *result) {
  @autoreleasepool {
    if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) return -3;
    if (!CGDisplayIsActive(display)) return -4;
    CGRect r = CGDisplayBounds(display);
    if (@available(macOS 15.2, *)) {
      return etch_capture_rect_rgba(r.origin.x, r.origin.y,
                                    r.size.width, r.size.height, result);
    }
    return etch_capture_rect_below_window_rgba(r.origin.x, r.origin.y,
                                                r.size.width, r.size.height, 0, result);
  }
}

// Exactly one pending sample. The native stream drains callbacks before stop returns.
typedef struct {
    EtchScrollStreamHandle *stream;
    EtchCaptureResult frame;
    CGRect region;
    uint32_t display;
    CGRect originalBounds;
    bool stopped;
} EtchSampler;
static void etch_sample(uint8_t *p, size_t len, uint32_t w, uint32_t h, void *ctx) {
    EtchSampler *sink = ctx;
    @synchronized (EtchPreviewMenu.class) {
        free(sink->frame.pixels);
        sink->frame = (EtchCaptureResult){p, len, w, h, NULL};
    }
}
static void etch_sample_failed(__unused int32_t code, __unused const char *msg, void *ctx) {
    @synchronized (EtchPreviewMenu.class) { ((EtchSampler *)ctx)->stopped = true; }
}
EtchSampler *etch_sample_start(uint32_t display, const uint32_t *r) {
    @autoreleasepool {
        if (!CGPreflightScreenCaptureAccess() || !CGDisplayIsActive(display) || !r[4] || !r[5]) return NULL;
        EtchSampler *s = calloc(1, sizeof(*s));
        if (!s) return NULL;
        CGRect d = CGDisplayBounds(display);
        s->display = display;
        s->originalBounds = d;
        double sx = d.size.width / r[4], sy = d.size.height / r[5];
        s->region = CGRectMake(d.origin.x + r[0]*sx, d.origin.y + r[1]*sy, r[2]*sx, r[3]*sy);
        char *error = NULL;
        s->stream = etch_scroll_stream_start(s->region.origin.x, s->region.origin.y,
            s->region.size.width, s->region.size.height, 15, etch_sample, etch_sample_failed, s, &error);
        if (error) etch_capture_error_free(error);
        if (!s->stream) { free(s); return NULL; }
        return s;
    }
}
int32_t etch_sample_take(EtchSampler *sink, EtchCaptureResult *out) {
    if (!CGDisplayIsActive(sink->display) ||
        !CGRectEqualToRect(CGDisplayBounds(sink->display), sink->originalBounds)) return -4;
    @synchronized (EtchPreviewMenu.class) {
        if (sink->stopped) return -3;
        if (!sink->frame.pixels) return 1;
        *out = sink->frame;
        sink->frame = (EtchCaptureResult){0};
        return 0;
    }
}
void etch_sample_stop(EtchSampler *sink) {
    etch_scroll_stream_stop(sink->stream);
    free(sink->frame.pixels);
    free(sink);
}
// Only invoked from a user action. A system prompt can outlive the HUD.
// It owns no sampler and must never start or resume scrolling on dismissal.
void etch_request_scroll_access(void) {
    static bool prompting = false; // main queue only
    dispatch_async(dispatch_get_main_queue(), ^{
        if (prompting || CGPreflightPostEventAccess()) return;
        prompting = true;
        CGRequestPostEventAccess();
        prompting = false;
    });
}

// Called only after the user explicitly starts automatic scrolling. Pin the
// window and PID at the centre of the selected region, never broadcast input.
bool etch_sample_advance(EtchSampler *sink, uint64_t *target, int32_t direction) {
    @autoreleasepool {
        if (!CGPreflightPostEventAccess() || !CGDisplayIsActive(sink->display) ||
            !CGRectEqualToRect(CGDisplayBounds(sink->display), sink->originalBounds)) return false;
        CGPoint pos = CGPointMake(CGRectGetMidX(sink->region), CGRectGetMidY(sink->region));
        int32_t pid = 0;
        uint32_t wid = 0;
        CGRect frame = CGRectZero;
        if (etch_capture_target_with_bounds(pos.x, pos.y, 0, &pid, &wid, &frame) != 1) return false;
        // AppKit uses window-local, bottom-left coordinates. Setting a
        // global CGEvent location afterwards invalidates this local point.
        CGPoint local = CGPointMake(pos.x - CGRectGetMinX(frame), CGRectGetMaxY(frame) - pos.y);
        uint64_t token = ((uint64_t)(uint32_t)pid << 32) | wid;
        if (pid <= 0 || !wid || (*target && *target != token)) return false;
        *target = token;
        int step = (int)fmax(8., fmin(180., sink->region.size.height / 5.));
        // A bare scroll event posted directly to a PID arrives in AppKit
        // without a window. Build a window-addressed event via public APIs,
        // and post only the converted wheel event to the locked process.
        NSEvent *address = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
            location:local modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
            windowNumber:wid context:nil eventNumber:0 clickCount:0 pressure:0];
        CGEventRef event = address.CGEvent ? CGEventCreateCopy(address.CGEvent) : NULL;
        if (!event) return false;
        CGEventSetType(event, kCGEventScrollWheel);
        int32_t delta = -direction * step;
        CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, 1);
        CGEventSetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1, delta);
        CGEventSetIntegerValueField(event, kCGScrollWheelEventDeltaAxis1, delta / 10);
        CGEventSetIntegerValueField(event, kCGScrollWheelEventFixedPtDeltaAxis1, delta * 65536 / 10);
        CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, wid);
        CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, wid);
        if (CGEventGetType(event) != kCGEventScrollWheel ||
            [NSEvent eventWithCGEvent:event].windowNumber != wid) {
            CFRelease(event);
            return false;
        }
        CGEventPostToPid(pid, event);
        CFRelease(event);
        return true;
    }
}

// Used by the opt-in integration test only. Fail closed before reading any
// screen pixels unless the test fixture covers this display. Secondary
// passive covers sit one level above floating windows.
bool etch_controlled_surface(uint32_t display) {
    @autoreleasepool {
        if (!CGPreflightScreenCaptureAccess() || !CGDisplayIsActive(display)) return false;
        CGRect screen = CGDisplayBounds(display);
        NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
        for (NSDictionary *info in windows) {
            NSInteger level = [info[(__bridge NSString *)kCGWindowLayer] intValue];
            if (level < 0 || level > NSFloatingWindowLevel + 1 ||
                [info[(__bridge NSString *)kCGWindowAlpha] doubleValue] <= 0) continue;
            CGRect bounds;
            if (!CGRectMakeWithDictionaryRepresentation(
                    (__bridge CFDictionaryRef)info[(__bridge NSString *)kCGWindowBounds], &bounds) ||
                !CGRectIntersectsRect(bounds, screen)) continue;
            pid_t pid = [info[(__bridge NSString *)kCGWindowOwnerPID] intValue];
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            // A GPUI test may have its own floating HUD. ScreenCaptureKit
            // excludes this process on the modern capture path. Continue
            // checking the windows underneath it on the same display.
            if (pid == NSProcessInfo.processInfo.processIdentifier && etch_filters_own_windows()) continue;
            BOOL fixture = [app.bundleIdentifier isEqualToString:@"com.etch.screenshot.testscene"];
            if (!fixture || !CGRectContainsRect(bounds,screen) ||
                (display == CGMainDisplayID() && level > NSFloatingWindowLevel)) {
                fprintf(stderr, "coverage failed: fixture=%d full=%d\n", fixture, CGRectContainsRect(bounds,screen));
                return false;
            }
            return true;
        }
        return false;
    }
}
