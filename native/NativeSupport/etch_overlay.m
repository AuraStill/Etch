// etch_overlay.m — 全屏交互式选区覆盖层（8 方向拖柄、方向键微调、长截图高度扩展）
//
// 内存安全：所有由 Swift 传入的 RGBA 像素在进入覆盖层时即拷贝为独立的 `CFDataRef` 副本，
// 彻底杜绝 `CGDataProviderCreateWithData` 借用临时指针引发的悬垂指针风险。

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef void (*EtchOverlayActionCallback)(int32_t action, double x, double y,
                                          double width, double height,
                                          void *context);

enum {
  ETCH_OVERLAY_CANCEL = 0,
  ETCH_OVERLAY_CONFIRM = 1,
  ETCH_OVERLAY_SCROLL = 2,
};

typedef enum {
  EtchSelectionGestureNone,
  EtchSelectionGestureCreate,
  EtchSelectionGestureMove,
  EtchSelectionGestureResize,
} EtchSelectionGesture;

typedef NS_OPTIONS(NSUInteger, EtchSelectionHandle) {
  EtchSelectionHandleNone = 0,
  EtchSelectionHandleLeft = 1 << 0,
  EtchSelectionHandleRight = 1 << 1,
  EtchSelectionHandleTop = 1 << 2,
  EtchSelectionHandleBottom = 1 << 3,
};

static const EtchSelectionHandle selection_handles[] = {
    EtchSelectionHandleTop | EtchSelectionHandleLeft,
    EtchSelectionHandleTop,
    EtchSelectionHandleTop | EtchSelectionHandleRight,
    EtchSelectionHandleRight,
    EtchSelectionHandleBottom | EtchSelectionHandleRight,
    EtchSelectionHandleBottom,
    EtchSelectionHandleBottom | EtchSelectionHandleLeft,
    EtchSelectionHandleLeft,
};

static const CGFloat minimum_selection_size = 6;
static const CGFloat selection_drag_threshold = 5;
static const CGFloat preferred_scroll_selection_height = 480;

static NSPoint selection_handle_center(NSRect rect, EtchSelectionHandle handle) {
  CGFloat x = NSMidX(rect);
  CGFloat y = NSMidY(rect);
  if (handle & EtchSelectionHandleLeft) x = NSMinX(rect);
  if (handle & EtchSelectionHandleRight) x = NSMaxX(rect);
  if (handle & EtchSelectionHandleTop) y = NSMinY(rect);
  if (handle & EtchSelectionHandleBottom) y = NSMaxY(rect);
  return NSMakePoint(x, y);
}

static char *overlay_copy_error(NSString *message) {
  const char *utf8 = message.UTF8String;
  return utf8 == NULL ? NULL : strdup(utf8);
}

static CGColorSpaceRef overlay_rgb_space(void) {
  static CGColorSpaceRef space = NULL;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    space = CGColorSpaceCreateDeviceRGB();
  });
  return space;
}

static BOOL overlay_checked_rgba_length(uint32_t width, uint32_t height,
                                        size_t *out_bytes) {
  if (width == 0 || height == 0) {
    return NO;
  }
  size_t w = (size_t)width;
  size_t h = (size_t)height;
  if (w > SIZE_MAX / 4 || h > SIZE_MAX / (w * 4)) {
    return NO;
  }
  if (out_bytes != NULL) {
    *out_bytes = w * h * 4;
  }
  return YES;
}

/// Copies caller-supplied RGBA bytes into an owned CFData-backed CGImage so the
/// overlay never holds a dangling pointer into transient Swift Data storage.
static CGImageRef overlay_create_cgimage(const uint8_t *rgba, size_t length,
                                         uint32_t width, uint32_t height,
                                         CGDataProviderRef *provider_out)
    CF_RETURNS_RETAINED;

static CGImageRef overlay_create_cgimage(const uint8_t *rgba, size_t length,
                                         uint32_t width, uint32_t height,
                                         CGDataProviderRef *provider_out) {
  size_t required = 0;
  if (rgba == NULL || !overlay_checked_rgba_length(width, height, &required) ||
      length < required || required > (size_t)LONG_MAX) {
    return NULL;
  }
  CFDataRef owned = CFDataCreate(kCFAllocatorDefault, rgba, (CFIndex)required);
  if (owned == NULL) {
    return NULL;
  }
  CGDataProviderRef provider = CGDataProviderCreateWithCFData(owned);
  CFRelease(owned);
  if (provider == NULL) {
    return NULL;
  }
  CGImageRef image = CGImageCreate(
      width, height, 8, 32, (size_t)width * 4, overlay_rgb_space(),
      kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big, provider, NULL,
      false, kCGRenderingIntentDefault);
  if (image == NULL) {
    CGDataProviderRelease(provider);
    return NULL;
  }
  if (provider_out != NULL) {
    *provider_out = provider;
  } else {
    CGDataProviderRelease(provider);
  }
  return image;
}

static NSRect normalized_rect(NSPoint start, NSPoint end) {
  return NSMakeRect(fmin(start.x, end.x), fmin(start.y, end.y),
                    fabs(end.x - start.x), fabs(end.y - start.y));
}

static NSPoint clamped_point(NSPoint point, NSRect bounds) {
  return NSMakePoint(fmin(fmax(point.x, NSMinX(bounds)), NSMaxX(bounds)),
                     fmin(fmax(point.y, NSMinY(bounds)), NSMaxY(bounds)));
}

@interface EtchCaptureHintView : NSVisualEffectView
@end

@implementation EtchCaptureHintView

- (NSView *)hitTest:(__unused NSPoint)point {
  return nil;
}

@end

@interface EtchCaptureOverlayView : NSView
@property(nonatomic) CGImageRef image;
@property(nonatomic) CGDataProviderRef provider;
@property(nonatomic) NSRect selection;
@property(nonatomic) EtchSelectionGesture gesture;
@property(nonatomic) NSPoint gestureStart;
@property(nonatomic) NSRect gestureOriginal;
@property(nonatomic) EtchSelectionHandle handle;
@property(nonatomic) BOOL dragged;
@property(nonatomic) BOOL selectionCommitted;
@property(nonatomic) BOOL scrollIntent;
@property(nonatomic) EtchOverlayActionCallback callback;
@property(nonatomic) void *callbackContext;
@property(nonatomic, strong) NSVisualEffectView *actionBar;
@property(nonatomic, strong) NSStackView *actionStack;
@property(nonatomic, strong) NSButton *cancelButton;
@property(nonatomic, strong) NSButton *scrollButton;
@property(nonatomic, strong) NSButton *confirmButton;
@property(nonatomic, strong) NSButton *exitButton;
@property(nonatomic, strong) NSVisualEffectView *hintBar;
@property(nonatomic, strong) NSTextField *hintLabel;
@property(nonatomic, strong) NSTrackingArea *cursorTrackingArea;
@end

@implementation EtchCaptureOverlayView

- (BOOL)isFlipped {
  return YES;
}

- (BOOL)acceptsFirstResponder {
  return YES;
}

- (BOOL)needsPanelToBecomeKey {
  return NO;
}

- (void)dealloc {
  if (_image != NULL) {
    CGImageRelease(_image);
  }
  if (_provider != NULL) {
    CGDataProviderRelease(_provider);
  }
}

- (void)configureButton:(NSButton *)button
                  title:(NSString *)title
                 action:(SEL)action {
  button.title = title;
  button.toolTip = title;
  button.target = self;
  button.action = action;
  button.bezelStyle = NSBezelStyleRounded;
  button.controlSize = NSControlSizeRegular;
  button.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
  button.focusRingType = NSFocusRingTypeNone;
  button.contentTintColor = NSColor.labelColor;
  button.wantsLayer = YES;
  [button.heightAnchor constraintEqualToConstant:32].active = YES;
}

- (void)buildChrome {
  self.exitButton = [NSButton buttonWithTitle:@"退出截图"
                                      target:self
                                      action:@selector(cancelSelection:)];
  [self configureButton:self.exitButton
                  title:@"退出截图"
                 action:@selector(cancelSelection:)];
  self.exitButton.controlSize = NSControlSizeSmall;
  self.exitButton.bordered = NO;
  self.exitButton.layer.cornerRadius = 10;
  self.exitButton.layer.backgroundColor = [NSColor colorWithWhite:0.09 alpha:0.9].CGColor;
  self.exitButton.attributedTitle = [[NSAttributedString alloc]
      initWithString:@"退出截图"
          attributes:@{NSForegroundColorAttributeName : NSColor.whiteColor,
                       NSFontAttributeName : self.exitButton.font}];
  [self.exitButton.widthAnchor constraintEqualToConstant:80].active = YES;
  self.exitButton.translatesAutoresizingMaskIntoConstraints = NO;
  [self addSubview:self.exitButton];

  self.hintBar = [[EtchCaptureHintView alloc] initWithFrame:NSZeroRect];
  self.hintBar.material = NSVisualEffectMaterialPopover;
  self.hintBar.blendingMode = NSVisualEffectBlendingModeWithinWindow;
  self.hintBar.state = NSVisualEffectStateActive;
  self.hintBar.wantsLayer = YES;
  self.hintBar.layer.cornerRadius = 15;
  self.hintBar.layer.borderWidth = 1;
  self.hintBar.layer.borderColor =
      [NSColor colorWithWhite:1 alpha:0.14].CGColor;
  self.hintBar.translatesAutoresizingMaskIntoConstraints = NO;
  [self addSubview:self.hintBar];

  self.hintLabel = [NSTextField labelWithString:@""];
  self.hintLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
  self.hintLabel.textColor = NSColor.labelColor;
  self.hintLabel.alignment = NSTextAlignmentCenter;
  self.hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
  [self.hintBar addSubview:self.hintLabel];

  self.actionBar = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
  self.actionBar.material = NSVisualEffectMaterialPopover;
  self.actionBar.blendingMode = NSVisualEffectBlendingModeWithinWindow;
  self.actionBar.state = NSVisualEffectStateActive;
  self.actionBar.wantsLayer = YES;
  self.actionBar.layer.cornerRadius = 16;
  self.actionBar.layer.borderWidth = 1;
  self.actionBar.layer.borderColor =
      [NSColor colorWithWhite:1 alpha:0.16].CGColor;
  self.actionBar.layer.shadowColor = NSColor.blackColor.CGColor;
  self.actionBar.layer.shadowOpacity = 0.16;
  self.actionBar.layer.shadowRadius = 18;
  self.actionBar.layer.shadowOffset = CGSizeMake(0, -5);
  self.actionBar.hidden = YES;
  self.actionBar.translatesAutoresizingMaskIntoConstraints = NO;
  [self addSubview:self.actionBar];

  self.actionStack = [[NSStackView alloc] initWithFrame:NSZeroRect];
  self.actionStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
  self.actionStack.alignment = NSLayoutAttributeCenterY;
  self.actionStack.spacing = 7;
  self.actionStack.edgeInsets = NSEdgeInsetsMake(7, 8, 7, 8);
  self.actionStack.translatesAutoresizingMaskIntoConstraints = NO;
  [self.actionBar addSubview:self.actionStack];

  self.cancelButton = [NSButton buttonWithTitle:@"退出"
                                         target:self
                                         action:@selector(cancelSelection:)];
  [self configureButton:self.cancelButton
                  title:@"退出"
                 action:@selector(cancelSelection:)];
  self.scrollButton = [NSButton buttonWithTitle:@"长截图"
                                         target:self
                                         action:@selector(scrollSelection:)];
  [self configureButton:self.scrollButton
                  title:@"长截图"
                 action:@selector(scrollSelection:)];
  self.confirmButton = [NSButton buttonWithTitle:@"完成截图"
                                          target:self
                                          action:@selector(confirmSelection:)];
  [self configureButton:self.confirmButton
                  title:@"完成截图"
                 action:@selector(confirmSelection:)];
  self.confirmButton.bordered = NO;
  self.confirmButton.layer.cornerRadius = 9;
  self.confirmButton.layer.backgroundColor = NSColor.controlAccentColor.CGColor;
  [self.confirmButton.widthAnchor constraintGreaterThanOrEqualToConstant:94].active = YES;
  self.cancelButton.toolTip = @"退出截图（Esc）";
  self.exitButton.toolTip = self.cancelButton.toolTip;
  self.confirmButton.keyEquivalent = @"\r";
  [self setScrollIntent:self.scrollIntent];
  [self.actionStack addArrangedSubview:self.cancelButton];
  [self.actionStack addArrangedSubview:self.scrollButton];
  [self.actionStack addArrangedSubview:self.confirmButton];

  [NSLayoutConstraint activateConstraints:@[
    [self.exitButton.leadingAnchor constraintEqualToAnchor:self.leadingAnchor
                                                 constant:24],
    [self.exitButton.topAnchor constraintEqualToAnchor:self.topAnchor constant:20],
    [self.hintBar.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
    [self.hintBar.topAnchor constraintEqualToAnchor:self.topAnchor constant:18],
    [self.hintBar.heightAnchor constraintEqualToConstant:32],
    [self.hintBar.widthAnchor constraintGreaterThanOrEqualToConstant:340],
    [self.hintLabel.leadingAnchor constraintEqualToAnchor:self.hintBar.leadingAnchor
                                                constant:16],
    [self.hintLabel.trailingAnchor constraintEqualToAnchor:self.hintBar.trailingAnchor
                                                 constant:-16],
    [self.hintLabel.centerYAnchor constraintEqualToAnchor:self.hintBar.centerYAnchor],
    [self.actionStack.leadingAnchor constraintEqualToAnchor:self.actionBar.leadingAnchor],
    [self.actionStack.trailingAnchor constraintEqualToAnchor:self.actionBar.trailingAnchor],
    [self.actionStack.topAnchor constraintEqualToAnchor:self.actionBar.topAnchor],
    [self.actionStack.bottomAnchor constraintEqualToAnchor:self.actionBar.bottomAnchor],
  ]];
}

- (instancetype)initWithFrame:(NSRect)frame
                        image:(CGImageRef)image
                     provider:(CGDataProviderRef)provider
                     callback:(EtchOverlayActionCallback)callback
                      context:(void *)context
                 scrollIntent:(BOOL)scrollIntent {
  self = [super initWithFrame:frame];
  if (self == nil) {
    return nil;
  }
  _image = image == NULL ? NULL : CGImageRetain(image);
  _provider = provider == NULL ? NULL : CGDataProviderRetain(provider);
  _callback = callback;
  _callbackContext = context;
  _scrollIntent = scrollIntent;
  _gesture = EtchSelectionGestureNone;
  _selection = NSZeroRect;
  self.wantsLayer = YES;
  self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [self buildChrome];
  return self;
}

- (BOOL)setImageData:(const uint8_t *)rgba
              length:(size_t)length
               width:(uint32_t)width
              height:(uint32_t)height
               error:(char **)error {
  size_t required = 0;
  if (rgba == NULL || !overlay_checked_rgba_length(width, height, &required) ||
      length < required) {
    if (error != NULL) {
      *error = overlay_copy_error(@"Invalid overlay image data");
    }
    return NO;
  }
  CGDataProviderRef provider = NULL;
  CGImageRef image =
      overlay_create_cgimage(rgba, length, width, height, &provider);
  if (provider == NULL || image == NULL) {
    if (provider != NULL) CGDataProviderRelease(provider);
    if (image != NULL) CGImageRelease(image);
    if (error != NULL) {
      *error = overlay_copy_error(@"Unable to create overlay image");
    }
    return NO;
  }
  if (_image != NULL) CGImageRelease(_image);
  if (_provider != NULL) CGDataProviderRelease(_provider);
  _image = image;
  _provider = provider;
  [self setNeedsDisplay:YES];
  return YES;
}

- (void)setScrollIntent:(BOOL)scrollIntent {
  _scrollIntent = scrollIntent;
  self.scrollButton.hidden = scrollIntent;
  self.scrollButton.title = @"长截图";
  self.confirmButton.attributedTitle = [[NSAttributedString alloc]
      initWithString:scrollIntent ? @"开始长截图" : @"完成截图"
          attributes:@{NSForegroundColorAttributeName : NSColor.whiteColor,
                       NSFontAttributeName : self.confirmButton.font}];
  self.confirmButton.toolTip = [self.confirmButton.title stringByAppendingString:@"（↩）"];
  self.scrollButton.toolTip = scrollIntent ? @"向下扩展选区" : @"切换到滚动长截图";
  self.hintLabel.stringValue =
      scrollIntent
          ? @"框选滚动内容    ↩  开始    Esc  退出"
          : @"拖动框选区域    ↩  完成    Esc  退出";
}

- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  [self.window makeFirstResponder:self];
}

- (void)updateTrackingAreas {
  [super updateTrackingAreas];
  if (self.cursorTrackingArea != nil) {
    [self removeTrackingArea:self.cursorTrackingArea];
  }
  self.cursorTrackingArea = [[NSTrackingArea alloc]
      initWithRect:self.bounds
           options:(NSTrackingMouseMoved | NSTrackingCursorUpdate |
                    NSTrackingActiveAlways | NSTrackingInVisibleRect)
             owner:self
          userInfo:nil];
  [self addTrackingArea:self.cursorTrackingArea];
}

- (void)drawRect:(NSRect)dirtyRect {
  [super drawRect:dirtyRect];
  NSRect bounds = self.bounds;

  if (self.image != NULL) {
    NSGraphicsContext *current = NSGraphicsContext.currentContext;
    CGContextRef context = current.CGContext;
    CGContextSaveGState(context);
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextTranslateCTM(context, 0, NSHeight(bounds));
    CGContextScaleCTM(context, 1, -1);
    CGContextDrawImage(context,
                       CGRectMake(0, 0, NSWidth(bounds), NSHeight(bounds)),
                       self.image);
    CGContextRestoreGState(context);
  } else {
    [[NSColor colorWithWhite:0 alpha:0.08] setFill];
    NSRectFill(bounds);
  }

  if (NSWidth(self.selection) < 1 || NSHeight(self.selection) < 1) {
    return;
  }

  NSBezierPath *mask = [NSBezierPath bezierPathWithRect:bounds];
  [mask appendBezierPathWithRect:self.selection];
  mask.windingRule = NSWindingRuleEvenOdd;
  [[NSColor colorWithWhite:0.015 alpha:0.34] setFill];
  [mask fill];

  NSBezierPath *outline =
      [NSBezierPath bezierPathWithRect:NSInsetRect(self.selection, 0.5, 0.5)];
  outline.lineWidth = 1;
  [[NSColor colorWithWhite:1 alpha:0.92] setStroke];
  [outline stroke];
  NSBezierPath *accent =
      [NSBezierPath bezierPathWithRect:NSInsetRect(self.selection, 1.5, 1.5)];
  accent.lineWidth = 2;
  [[NSColor colorWithSRGBRed:0.10 green:0.54 blue:1 alpha:1] setStroke];
  [accent stroke];

  const CGFloat handleLength = 12;
  const CGFloat handleThickness = 4;
  [NSColor.whiteColor setFill];
  for (NSUInteger index = 0;
       index < sizeof(selection_handles) / sizeof(selection_handles[0]); index++) {
    EtchSelectionHandle direction = selection_handles[index];
    NSPoint point = selection_handle_center(self.selection, direction);
    BOOL vertical = (direction & (EtchSelectionHandleLeft | EtchSelectionHandleRight)) != 0;
    BOOL horizontal = (direction & (EtchSelectionHandleTop | EtchSelectionHandleBottom)) != 0;
    BOOL corner = vertical && horizontal;
    CGFloat width = corner ? 9 : (vertical ? handleThickness : handleLength);
    CGFloat height = corner ? 9 : (vertical ? handleLength : handleThickness);
    NSRect handle = NSMakeRect(point.x - width / 2, point.y - height / 2,
                               width, height);
    NSBezierPath *path =
        [NSBezierPath bezierPathWithRoundedRect:handle
                                        xRadius:corner ? 2.5 : 1.8
                                        yRadius:corner ? 2.5 : 1.8];
    [path fill];
    [path setLineWidth:1];
    [[NSColor colorWithSRGBRed:0.12 green:0.48 blue:1 alpha:1] setStroke];
    [path stroke];
  }

  // Match safeCrop's outward rounding. Backing scale alone is inaccurate
  // on scaled displays and before the native snapshot has arrived.
  NSRect measuredRect = self.selection;
  NSString *unit = @"点";
  if (self.image != NULL && NSWidth(bounds) > 0 && NSHeight(bounds) > 0) {
    CGFloat sx = CGImageGetWidth(self.image) / NSWidth(bounds);
    CGFloat sy = CGImageGetHeight(self.image) / NSHeight(bounds);
    CGRect pixels = CGRectApplyAffineTransform(self.selection, CGAffineTransformMakeScale(sx, sy));
    measuredRect = CGRectIntegral(CGRectIntersection(pixels,
        CGRectMake(0, 0, CGImageGetWidth(self.image), CGImageGetHeight(self.image))));
    unit = @"px";
  }
  NSString *dimensions = [NSString stringWithFormat:@"%.0f × %.0f %@",
      NSWidth(measuredRect), NSHeight(measuredRect), unit];
  NSDictionary<NSAttributedStringKey, id> *attributes = @{
    NSFontAttributeName : [NSFont monospacedDigitSystemFontOfSize:11
                                                          weight:NSFontWeightSemibold],
    NSForegroundColorAttributeName : NSColor.whiteColor,
  };
  NSSize measured = [dimensions sizeWithAttributes:attributes];
  NSRect badge = NSMakeRect(
      fmax(4, fmin(NSMinX(self.selection) + 7, NSWidth(bounds) - measured.width - 20)),
      NSMinY(self.selection) > 38 ? NSMinY(self.selection) - 29
                                  : NSMinY(self.selection) + 8,
      measured.width + 16, 22);
  [[NSColor colorWithWhite:0.04 alpha:0.84] setFill];
  [[NSBezierPath bezierPathWithRoundedRect:badge xRadius:6 yRadius:6] fill];
  [dimensions drawAtPoint:NSMakePoint(NSMinX(badge) + 8, NSMinY(badge) + 5)
           withAttributes:attributes];
}

- (BOOL)hasValidSelection {
  return NSWidth(self.selection) >= minimum_selection_size &&
         NSHeight(self.selection) >= minimum_selection_size;
}

- (EtchSelectionHandle)handleAtPoint:(NSPoint)point {
  if (![self hasValidSelection]) return EtchSelectionHandleNone;

  const CGFloat hitRadius = 9;
  // Even the smallest selection needs an interior region for confirming and moving.
  NSRect interior = NSInsetRect(self.selection,
      fmin(hitRadius, NSWidth(self.selection) / 4),
      fmin(hitRadius, NSHeight(self.selection) / 4));
  if (NSPointInRect(point, interior)) return EtchSelectionHandleNone;

  EtchSelectionHandle closestHandle = EtchSelectionHandleNone;
  CGFloat closestDistance = hitRadius;
  for (NSUInteger index = 0;
       index < sizeof(selection_handles) / sizeof(selection_handles[0]); index++) {
    EtchSelectionHandle handle = selection_handles[index];
    NSPoint center = selection_handle_center(self.selection, handle);
    CGFloat distance = hypot(point.x - center.x, point.y - center.y);
    if (distance < closestDistance) {
      closestDistance = distance;
      closestHandle = handle;
    }
  }
  return closestHandle;
}

- (void)resetCursorRects {
  [super resetCursorRects];
  [self addCursorRect:self.bounds cursor:NSCursor.crosshairCursor];
}

- (void)mouseMoved:(NSEvent *)event {
  NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
  EtchSelectionHandle handle = [self handleAtPoint:point];
  if (handle == EtchSelectionHandleTop || handle == EtchSelectionHandleBottom) {
    [NSCursor.resizeUpDownCursor set];
  } else if (handle == EtchSelectionHandleLeft || handle == EtchSelectionHandleRight) {
    [NSCursor.resizeLeftRightCursor set];
  } else if (handle == EtchSelectionHandleNone && NSPointInRect(point, self.selection)) {
    [NSCursor.openHandCursor set];
  } else {
    [NSCursor.crosshairCursor set];
  }
}

- (void)cursorUpdate:(NSEvent *)event {
  [self mouseMoved:event];
}

- (void)mouseDown:(NSEvent *)event {
  if (self.selectionCommitted) return;
  [self.window makeFirstResponder:self];
  NSPoint point = clamped_point([self convertPoint:event.locationInWindow
                                           fromView:nil],
                                self.bounds);
  self.gestureStart = point;
  self.dragged = NO;
  self.handle = [self handleAtPoint:point];
  if (self.handle != EtchSelectionHandleNone) {
    self.gesture = EtchSelectionGestureResize;
    self.gestureOriginal = self.selection;
    return;
  }
  if ([self hasValidSelection] && NSPointInRect(point, self.selection)) {
    self.gesture = EtchSelectionGestureMove;
    self.gestureOriginal = self.selection;
    return;
  }
  self.gesture = EtchSelectionGestureCreate;
  self.selection = NSZeroRect;
  self.actionBar.hidden = YES;
  self.hintBar.hidden = YES;
  [self setNeedsDisplay:YES];
}

- (NSRect)resizedRectBy:(NSSize)delta {
  NSRect rect = self.gestureOriginal;
  CGFloat left = NSMinX(rect);
  CGFloat right = NSMaxX(rect);
  CGFloat top = NSMinY(rect);
  CGFloat bottom = NSMaxY(rect);
  if (self.handle & EtchSelectionHandleLeft) {
    left = fmin(fmax(left + delta.width, NSMinX(self.bounds)), right - minimum_selection_size);
  }
  if (self.handle & EtchSelectionHandleRight) {
    right = fmin(fmax(right + delta.width, left + minimum_selection_size), NSMaxX(self.bounds));
  }
  if (self.handle & EtchSelectionHandleTop) {
    top = fmin(fmax(top + delta.height, NSMinY(self.bounds)), bottom - minimum_selection_size);
  }
  if (self.handle & EtchSelectionHandleBottom) {
    bottom = fmin(fmax(bottom + delta.height, top + minimum_selection_size), NSMaxY(self.bounds));
  }
  return NSMakeRect(left, top, right - left, bottom - top);
}

- (NSRect)moveRect:(NSRect)rect by:(NSSize)delta {
  rect.origin.x = fmin(fmax(rect.origin.x + delta.width, NSMinX(self.bounds)),
                       NSMaxX(self.bounds) - NSWidth(rect));
  rect.origin.y = fmin(fmax(rect.origin.y + delta.height, NSMinY(self.bounds)),
                       NSMaxY(self.bounds) - NSHeight(rect));
  return rect;
}

- (void)updateGestureForEvent:(NSEvent *)event {
  if (self.gesture == EtchSelectionGestureNone) return;
  NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
  NSSize delta = NSMakeSize(point.x - self.gestureStart.x, point.y - self.gestureStart.y);
  self.dragged =
      self.dragged ||
      hypot(delta.width, delta.height) >= selection_drag_threshold;
  if (!self.dragged) {
    return;
  }
  switch (self.gesture) {
    case EtchSelectionGestureCreate:
      self.selection = normalized_rect(self.gestureStart, clamped_point(point, self.bounds));
      break;
    case EtchSelectionGestureMove:
      self.selection = [self moveRect:self.gestureOriginal by:delta];
      break;
    case EtchSelectionGestureResize:
      self.selection = [self resizedRectBy:delta];
      break;
    case EtchSelectionGestureNone:
      break;
  }
  self.actionBar.hidden = YES;
  [self setNeedsDisplay:YES];
}

- (void)mouseDragged:(NSEvent *)event {
  [self updateGestureForEvent:event];
}

- (void)mouseUp:(NSEvent *)event {
  if (self.gesture == EtchSelectionGestureNone) {
    return;
  }
  // The release can be newer than the last coalesced drag event.
  [self updateGestureForEvent:event];
  EtchSelectionGesture gesture = self.gesture;
  self.gesture = EtchSelectionGestureNone;
  self.handle = EtchSelectionHandleNone;
  if (![self hasValidSelection]) {
    self.selection = NSZeroRect;
    [self setScrollIntent:self.scrollIntent];
    self.hintBar.hidden = NO;
    self.hintLabel.hidden = NO;
    [self setNeedsDisplay:YES];
    return;
  }
  if (gesture == EtchSelectionGestureMove && !self.dragged) {
    [self commitAction:self.scrollIntent ? ETCH_OVERLAY_SCROLL
                                         : ETCH_OVERLAY_CONFIRM];
    return;
  }
  self.hintLabel.hidden = YES;
  self.hintBar.hidden = YES;
  [self layoutActionBar];
  [self setNeedsDisplay:YES];
}

- (void)layoutActionBar {
  if (self.scrollIntent) {
    CGFloat expandedHeight = [self expandedScrollSelectionHeight];
    self.scrollButton.hidden = expandedHeight <= NSHeight(self.selection);
    self.scrollButton.title = [NSString stringWithFormat:@"扩展到 %.0f 点", expandedHeight];
  }
  self.hintLabel.stringValue = self.scrollIntent
      ? @"方向键微调    ↩  开始长截图    Esc  退出"
      : @"方向键微调    ↩  完成截图    Esc  退出";
  self.hintBar.hidden = NSMinY(self.selection) < 86;
  self.hintLabel.hidden = self.hintBar.hidden;
  [self layoutSubtreeIfNeeded];
  NSSize size = self.actionBar.fittingSize;
  CGFloat edge = 12;
  CGFloat gap = 14;
  CGFloat safeBottom = 84;
  CGFloat y = NSMaxY(self.selection) + gap;
  if (y + size.height > NSHeight(self.bounds) - safeBottom) {
    y = NSMinY(self.selection) - size.height - gap;
  }
  if (y < edge) {
    y = fmax(edge, NSMaxY(self.selection) - size.height - gap);
  }
  CGFloat x = NSMidX(self.selection) - size.width / 2;
  x = fmin(fmax(x, edge), NSWidth(self.bounds) - size.width - edge);
  self.actionBar.frame = NSMakeRect(x, y, size.width, size.height);
  self.actionBar.hidden = NO;
  if (NSIntersectsRect(self.actionBar.frame, self.hintBar.frame)) {
    self.hintBar.hidden = YES;
  }
}

- (void)commitAction:(int32_t)action {
  if (self.callback == NULL || self.selectionCommitted ||
      self.gesture != EtchSelectionGestureNone || ![self hasValidSelection]) {
    return;
  }
  self.selectionCommitted = YES;
  if (action == ETCH_OVERLAY_SCROLL) {
    self.hintLabel.stringValue = @"正在启动长截图，请稍候…  ·  Esc 取消";
    self.hintLabel.hidden = NO;
    self.hintBar.hidden = NO;
    self.confirmButton.layer.backgroundColor = NSColor.clearColor.CGColor;
    self.confirmButton.title = @"正在启动…";
    self.confirmButton.enabled = NO;
    self.scrollButton.enabled = NO;
    self.cancelButton.enabled = NO;
    [self layoutSubtreeIfNeeded];
    [self setNeedsDisplay:YES];
  }
  self.callback(action, NSMinX(self.selection), NSMinY(self.selection),
                NSWidth(self.selection), NSHeight(self.selection),
                self.callbackContext);
}

- (void)cancelSelection:(id)sender {
  if (self.callback != NULL) {
    EtchOverlayActionCallback callback = self.callback;
    self.callback = NULL;
    self.gesture = EtchSelectionGestureNone;
    self.selectionCommitted = YES;
    callback(ETCH_OVERLAY_CANCEL, 0, 0, 0, 0, self.callbackContext);
  }
}

- (void)confirmSelection:(id)sender {
  [self commitAction:self.scrollIntent ? ETCH_OVERLAY_SCROLL
                                      : ETCH_OVERLAY_CONFIRM];
}

- (void)scrollSelection:(id)sender {
  if (self.selectionCommitted || ![self hasValidSelection]) {
    return;
  }
  CGFloat expandedHeight = [self expandedScrollSelectionHeight];
  if (self.scrollIntent) {
    NSRect selection = self.selection;
    selection.size.height = expandedHeight;
    self.selection = selection;
    [self layoutActionBar];
    [self setNeedsDisplay:YES];
    return;
  }
  if (expandedHeight > NSHeight(self.selection)) {
    // Show the option while the selection is still visible and adjustable.
    self.scrollIntent = YES;
    [self layoutActionBar];
    return;
  }
  [self commitAction:ETCH_OVERLAY_SCROLL];
}

- (CGFloat)expandedScrollSelectionHeight {
  return fmax(NSHeight(self.selection),
      fmin(preferred_scroll_selection_height, NSMaxY(self.bounds) - NSMinY(self.selection)));
}

- (void)keyDown:(NSEvent *)event {
  if (event.keyCode == 53) {
    [self cancelSelection:nil];
    return;
  }
  if (self.selectionCommitted) return;
  if (event.keyCode == 36 || event.keyCode == 76) {
    [self confirmSelection:nil];
    return;
  }
  if ([self hasValidSelection] && self.gesture == EtchSelectionGestureNone) {
    CGFloat distance = (event.modifierFlags & NSEventModifierFlagShift) ? 10 : 1;
    NSSize delta = NSZeroSize;
    switch (event.keyCode) {
      case 123: delta.width = -distance; break;
      case 124: delta.width = distance; break;
      case 125: delta.height = distance; break;
      case 126: delta.height = -distance; break;
    }
    if (!NSEqualSizes(delta, NSZeroSize)) {
      self.selection = [self moveRect:self.selection by:delta];
      [self layoutActionBar];
      [self setNeedsDisplay:YES];
      return;
    }
  }
  [super keyDown:event];
}

@end

static NSMutableDictionary<NSValue *, EtchCaptureOverlayView *> *
    etch_overlay_views = nil;

static void ensure_overlay_map(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    etch_overlay_views = [NSMutableDictionary dictionary];
  });
}

int32_t etch_overlay_install(void *owner_window, const uint8_t *rgba,
                             size_t length, uint32_t pixel_width,
                             uint32_t pixel_height, double logical_width,
                             double logical_height, BOOL scroll_intent,
                             EtchOverlayActionCallback callback,
                             void *context, char **error) {
  if (error != NULL) {
    *error = NULL;
  }
  size_t required = 0;
  BOOL has_image =
      rgba != NULL &&
      overlay_checked_rgba_length(pixel_width, pixel_height, &required) &&
      length >= required;
  if (owner_window == NULL || callback == NULL ||
      (rgba != NULL && !has_image)) {
    if (error != NULL) {
      *error = overlay_copy_error(@"Invalid native overlay arguments");
    }
    return -1;
  }

  __block int32_t status = 0;
  void (^install)(void) = ^{
    ensure_overlay_map();
    NSWindow *window = (__bridge NSWindow *)owner_window;
    NSView *content = window.contentView;
    if (content == nil) {
      status = -2;
      if (error != NULL) {
        *error = overlay_copy_error(@"Etch window has no content view");
      }
      return;
    }
    NSValue *key = [NSValue valueWithNonretainedObject:window];
    EtchCaptureOverlayView *old = etch_overlay_views[key];
    [old removeFromSuperview];

    CGDataProviderRef provider = NULL;
    CGImageRef image = NULL;
    if (has_image) {
      image = overlay_create_cgimage(rgba, length, pixel_width, pixel_height,
                                     &provider);
      if (provider == NULL || image == NULL) {
        if (provider != NULL) CGDataProviderRelease(provider);
        if (image != NULL) CGImageRelease(image);
        status = -3;
        if (error != NULL) {
          *error = overlay_copy_error(@"Unable to create native overlay image");
        }
        return;
      }
    }
    NSRect frame = content.bounds;
    EtchCaptureOverlayView *view =
        [[EtchCaptureOverlayView alloc] initWithFrame:frame
                                               image:image
                                            provider:provider
                                            callback:callback
                                             context:context
                                        scrollIntent:scroll_intent];
    if (image != NULL) CGImageRelease(image);
    if (provider != NULL) CGDataProviderRelease(provider);
    [content addSubview:view positioned:NSWindowAbove relativeTo:nil];
    etch_overlay_views[key] = view;
    [window makeFirstResponder:view];
    (void)logical_width;
    (void)logical_height;
  };

  if ([NSThread isMainThread]) {
    install();
  } else {
    dispatch_sync(dispatch_get_main_queue(), install);
  }
  return status;
}

int32_t etch_overlay_set_image(void *owner_window, const uint8_t *rgba,
                               size_t length, uint32_t pixel_width,
                               uint32_t pixel_height, char **error) {
  if (error != NULL) {
    *error = NULL;
  }
  __block int32_t status = 0;
  void (^update)(void) = ^{
    ensure_overlay_map();
    NSWindow *window = (__bridge NSWindow *)owner_window;
    EtchCaptureOverlayView *view =
        etch_overlay_views[[NSValue valueWithNonretainedObject:window]];
    if (view == nil) {
      status = -2;
      if (error != NULL) {
        *error = overlay_copy_error(@"Etch overlay is not available");
      }
      return;
    }
    if (![view setImageData:rgba
                     length:length
                      width:pixel_width
                     height:pixel_height
                      error:error]) {
      status = -3;
    }
  };
  if ([NSThread isMainThread]) {
    update();
  } else {
    dispatch_sync(dispatch_get_main_queue(), update);
  }
  return status;
}

void etch_overlay_set_scroll_intent(void *owner_window, BOOL scroll_intent) {
  void (^update)(void) = ^{
    ensure_overlay_map();
    NSWindow *window = (__bridge NSWindow *)owner_window;
    EtchCaptureOverlayView *view =
        etch_overlay_views[[NSValue valueWithNonretainedObject:window]];
    view.scrollIntent = scroll_intent;
  };
  if ([NSThread isMainThread]) {
    update();
  } else {
    dispatch_sync(dispatch_get_main_queue(), update);
  }
}

void etch_overlay_dismiss(void *owner_window) {
  void (^dismiss)(void) = ^{
    ensure_overlay_map();
    NSWindow *window = (__bridge NSWindow *)owner_window;
    NSValue *key = [NSValue valueWithNonretainedObject:window];
    EtchCaptureOverlayView *view = etch_overlay_views[key];
    if (view != nil) {
      [view removeFromSuperview];
      [etch_overlay_views removeObjectForKey:key];
    }
  };
  if ([NSThread isMainThread]) {
    dismiss();
  } else {
    dispatch_sync(dispatch_get_main_queue(), dismiss);
  }
}
