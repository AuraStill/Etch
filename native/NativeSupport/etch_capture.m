// etch_capture.m — macOS 系统屏幕与窗口采集层（ScreenCaptureKit / WindowServer / Accelerate）
//
// 关键并发与内存约束：
// - 单帧 SCK 截图使用原子三态 `EtchScreenshotBox`（PENDING / COMPLETED / TIMED_OUT），
//   确保超时后的晚到回调不会造成 `CMSampleBufferRef` 泄漏；
// - 60 FPS `SCStream` 回调通过 `SCStreamFrameInfoStatus == SCFrameStatusComplete` 过滤空闲/无效帧，
//   并使用 `vImagePermuteChannels_ARGB8888` 将 BGRA 转为 RGBA 后把 `malloc` 缓冲区所有权移交给调用方；
// - 全局滚轮监测区域（`etch_scroll_region`）由 `os_unfair_lock` 保护，避免主线程与全局事件回调数据竞争。

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Accelerate/Accelerate.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <os/lock.h>

#include <stdint.h>
#include <stdatomic.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "include/EtchNativeSupport.h"

struct EtchScrollStreamHandle {
  void *object;
};

static char etch_sample_queue_key;
static id etch_scroll_monitor = nil;
static _Atomic(uint64_t) etch_scroll_event_count = 0;
static _Atomic(int64_t) etch_scroll_distance_millipoints = 0;
static os_unfair_lock etch_scroll_region_lock = OS_UNFAIR_LOCK_INIT;
static NSRect etch_scroll_region;
static BOOL etch_scroll_region_is_set = NO;
static id etch_application_observer = nil;
static _Atomic(int32_t) etch_last_external_app_pid = 0;
static SCShareableContent *etch_cached_shareable_content = nil;
static NSTimeInterval etch_shareable_content_timestamp = 0;

static char *copy_error(NSString *message) {
  const char *utf8 = message.UTF8String;
  return utf8 == NULL ? NULL : strdup(utf8);
}

static CGColorSpaceRef etch_srgb_space(void) {
  static CGColorSpaceRef space = NULL;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  });
  return space;
}

static SCShareableContent *etch_shareable_content_sync(BOOL allow_cache,
                                                       NSError **error) {
  @synchronized([SCShareableContent class]) {
    NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
    if (allow_cache && etch_cached_shareable_content != nil &&
        now - etch_shareable_content_timestamp < 5.0) {
      return etch_cached_shareable_content;
    }

    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    __block SCShareableContent *content = nil;
    __block NSError *content_error = nil;
    [SCShareableContent
        getShareableContentExcludingDesktopWindows:NO
                             onScreenWindowsOnly:NO
                              completionHandler:^(SCShareableContent *value,
                                                  NSError *value_error) {
                                content = value;
                                content_error = value_error;
                                dispatch_semaphore_signal(ready);
                              }];
    if (dispatch_semaphore_wait(
            ready, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC)) != 0) {
      if (error != NULL) {
        *error = [NSError
            errorWithDomain:@"com.etch.capture"
                       code:-1
                   userInfo:@{
                     NSLocalizedDescriptionKey :
                         @"Timed out while preparing ScreenCaptureKit"
                   }];
      }
      return nil;
    }
    if (content == nil) {
      if (error != NULL) {
        *error = content_error;
      }
      return nil;
    }
    etch_cached_shareable_content = content;
    etch_shareable_content_timestamp = NSDate.timeIntervalSinceReferenceDate;
    return content;
  }
}

/// Transfers ownership of a ScreenCaptureKit single-frame sample safely across
/// a bounded semaphore wait so a late completion cannot retain a surface.
@interface EtchScreenshotBox : NSObject {
@public
  _Atomic(int32_t) state;
  CMSampleBufferRef sample;
  NSError *error;
}
@end

enum {
  ETCH_SCREENSHOT_PENDING = 0,
  ETCH_SCREENSHOT_COMPLETED = 1,
  ETCH_SCREENSHOT_TIMED_OUT = 2,
};

@implementation EtchScreenshotBox

- (void)dealloc {
  if (sample != NULL) {
    CFRelease(sample);
    sample = NULL;
  }
}

@end

static CMSampleBufferRef etch_capture_sck_sample_sync(
    SCContentFilter *filter, SCStreamConfiguration *configuration,
    NSError **error_out) API_AVAILABLE(macos(15.2)) {
  dispatch_semaphore_t captured = dispatch_semaphore_create(0);
  EtchScreenshotBox *box = [[EtchScreenshotBox alloc] init];
  atomic_init(&box->state, ETCH_SCREENSHOT_PENDING);
  [SCScreenshotManager captureSampleBufferWithFilter:filter
      configuration:configuration completionHandler:^(CMSampleBufferRef value, NSError *error) {
          int32_t expected = ETCH_SCREENSHOT_PENDING;
          if (atomic_compare_exchange_strong(&box->state, &expected,
                                             ETCH_SCREENSHOT_COMPLETED)) {
            if (value != NULL) {
              box->sample = (CMSampleBufferRef)CFRetain(value);
            }
            box->error = error;
            dispatch_semaphore_signal(captured);
          }
        }];
  if (dispatch_semaphore_wait(
          captured, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC)) != 0) {
    int32_t expected = ETCH_SCREENSHOT_PENDING;
    if (atomic_compare_exchange_strong(&box->state, &expected,
                                       ETCH_SCREENSHOT_TIMED_OUT)) {
      if (error_out != NULL) {
        *error_out = [NSError
            errorWithDomain:@"com.etch.capture"
                       code:-1
                   userInfo:@{
                     NSLocalizedDescriptionKey :
                         @"Timed out while capturing ScreenCaptureKit sample"
                   }];
      }
      return NULL;
    }
    // Completion raced with timeout and won CAS; wait until it finishes
    // writing box->sample / box->error and signals `captured` (microseconds)
    // so reads below strictly happen-after its writes.
    dispatch_semaphore_wait(captured, DISPATCH_TIME_FOREVER);
  }
  if (error_out != NULL) {
    *error_out = box->error;
  }
  CMSampleBufferRef result = box->sample;
  box->sample = NULL;
  return result;
}

// Use the same sRGB BGRA path for the frozen frame and the live stream.
// Keeping the system sample only while copying avoids a full-display
// CGImage and its drawing cache in every long capture.
static bool etch_copy_sample(CMSampleBufferRef sampleBuffer,
                             EtchCaptureResult *out) {
  CVPixelBufferRef pixel_buffer = CMSampleBufferGetImageBuffer(sampleBuffer);
  if (pixel_buffer == NULL ||
      CVPixelBufferGetPixelFormatType(pixel_buffer) !=
          kCVPixelFormatType_32BGRA ||
      CVPixelBufferLockBaseAddress(pixel_buffer, kCVPixelBufferLock_ReadOnly) !=
          kCVReturnSuccess) {
    return false;
  }

  const size_t width = CVPixelBufferGetWidth(pixel_buffer);
  const size_t height = CVPixelBufferGetHeight(pixel_buffer);
  const size_t source_stride = CVPixelBufferGetBytesPerRow(pixel_buffer);
  const uint8_t *source = CVPixelBufferGetBaseAddress(pixel_buffer);
  if (source != NULL && width > 0 && height > 0 &&
      source_stride / 4 >= width &&
      width <= UINT32_MAX && height <= UINT32_MAX &&
      width <= SIZE_MAX / 4 && height <= SIZE_MAX / (width * 4)) {
    const size_t target_stride = width * 4;
    uint8_t *rgba = malloc(target_stride * height);
    if (rgba != NULL) {
      vImage_Buffer src = {
          .data = (void *)source,
          .height = height,
          .width = width,
          .rowBytes = source_stride,
      };
      vImage_Buffer dst = {
          .data = rgba,
          .height = height,
          .width = width,
          .rowBytes = target_stride,
      };
      const uint8_t permutation[4] = {2, 1, 0, 3};
      vImage_Error result = vImagePermuteChannels_ARGB8888(
          &src, &dst, permutation, kvImageNoFlags);
      // The caller owns only the RGBA copy. Release the surface lock first.
      CVPixelBufferUnlockBaseAddress(pixel_buffer, kCVPixelBufferLock_ReadOnly);
      if (result == kvImageNoError) {
        out->pixels = rgba;
        out->length = target_stride * height;
        out->width = (uint32_t)width;
        out->height = (uint32_t)height;
        return true;
      }
      free(rgba);
      return false;
    }
  }
  CVPixelBufferUnlockBaseAddress(pixel_buffer, kCVPixelBufferLock_ReadOnly);
  return false;
}

static bool etch_capture_sck_rgba(SCContentFilter *filter,
                                  SCStreamConfiguration *configuration,
                                  EtchCaptureResult *out,
                                  NSError **error) API_AVAILABLE(macos(15.2)) {
  CMSampleBufferRef sample =
      etch_capture_sck_sample_sync(filter, configuration, error);
  if (sample == NULL) return false;
  bool ok = etch_copy_sample(sample, out);
  CFRelease(sample);
  return ok;
}

@interface EtchRegionFrameOutput : NSObject <SCStreamOutput, SCStreamDelegate> {
@public
  os_unfair_lock _callback_lock;
  _Atomic(bool) _stream_stopped;
  NSError *_stop_error;  // Guarded by _callback_lock.
@private
  // Accessed only on sample_queue. ScreenCaptureKit may send the only
  // complete frame of a stationary display before startCapture returns.
  BOOL _published;
  CMSampleBufferRef _earlySample;
}
@property(nonatomic, strong) SCStream *stream;
@property(nonatomic, strong) dispatch_queue_t sample_queue;
@property(nonatomic) EtchStreamFrameCallback callback;
@property(nonatomic) EtchStreamStoppedCallback stopped_callback;
@property(nonatomic) void *callback_context;
@property(atomic) BOOL accepts_frames;
- (void)publishFrames;
@end

@implementation EtchRegionFrameOutput

- (instancetype)init {
  self = [super init];
  if (self != nil) {
    _callback_lock = OS_UNFAIR_LOCK_INIT;
    atomic_init(&_stream_stopped, false);
  }
  return self;
}

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
                   ofType:(SCStreamOutputType)type {
  if (type != SCStreamOutputTypeScreen || sampleBuffer == NULL) {
    return;
  }
  CFArrayRef attachments =
      CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
  if (attachments != NULL && CFArrayGetCount(attachments) > 0) {
    NSDictionary *info =
        (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0);
    NSNumber *status = info[SCStreamFrameInfoStatus];
    if (status != nil && status.integerValue != SCFrameStatusComplete) {
      return;
    }
  }
  if (!_published) {
    if (!CMSampleBufferGetImageBuffer(sampleBuffer)) return;
    if (_earlySample) CFRelease(_earlySample);
    _earlySample = (CMSampleBufferRef)CFRetain(sampleBuffer);
    return;
  }
  [self deliver:sampleBuffer];
}

- (void)publishFrames {
  _published = YES;
  CMSampleBufferRef early = _earlySample;
  _earlySample = NULL;
  if (early) {
    [self deliver:early];
    CFRelease(early);
  }
}

- (void)dealloc {
  if (_earlySample) CFRelease(_earlySample);
}

- (void)deliver:(CMSampleBufferRef)sampleBuffer {
  if (!self.accepts_frames) return;
  EtchCaptureResult frame = {0};
  if (!etch_copy_sample(sampleBuffer, &frame)) return;
  if (self.accepts_frames) {
    self.callback(frame.pixels, frame.length, frame.width, frame.height,
                  self.callback_context);
  } else {
    free(frame.pixels);
  }
}

- (void)stream:(__unused SCStream *)stream didStopWithError:(NSError *)error {
  if (error != nil) {
    NSLog(@"Etch SCStream stopped with error (%ld): %@", (long)error.code,
          error.localizedDescription);
  }
  os_unfair_lock_lock(&_callback_lock);
  _stop_error = error;
  atomic_store_explicit(&_stream_stopped, true, memory_order_release);
  self.accepts_frames = NO;
  EtchStreamStoppedCallback stopped = self.stopped_callback;
  void *context = self.callback_context;
  self.stopped_callback = NULL;
  if (stopped != NULL) {
    int32_t code = error != nil ? (int32_t)error.code : 0;
    const char *message =
        error != nil ? error.localizedDescription.UTF8String : NULL;
    stopped(code, message, context);
  }
  os_unfair_lock_unlock(&_callback_lock);
}

@end

static int32_t etch_capture_image_result(CGImageRef image,
                                         EtchCaptureResult *result);

static bool valid_capture_rect(CGRect rect) {
  return rect.size.width > 0 && rect.size.height > 0 &&
         isfinite(CGRectGetMinX(rect)) && isfinite(CGRectGetMinY(rect)) &&
         isfinite(CGRectGetMaxX(rect)) && isfinite(CGRectGetMaxY(rect));
}

bool etch_capture_geometry(CGRect display, CGRect selection, double scale,
                           EtchCaptureGeometry *geometry) {
  if (!geometry || !valid_capture_rect(display) || !valid_capture_rect(selection) ||
      !isfinite(scale) || scale <= 0 || !CGRectContainsRect(display, selection)) {
    return false;
  }
  double w = round(selection.size.width * scale);
  double h = round(selection.size.height * scale);
  if (w < 1 || h < 1 || w > UINT32_MAX || h > UINT32_MAX ||
      (size_t)w > SIZE_MAX / 4 / (size_t)h) {
    return false;
  }
  geometry->sourceRect = CGRectOffset(selection, -display.origin.x, -display.origin.y);
  geometry->width = (uint32_t)w;
  geometry->height = (uint32_t)h;
  return true;
}

// ScreenCaptureKit already reports the oriented display bounds in desktop
// points. A selection belongs to exactly one display, even at a shared edge.
static SCContentFilter *etch_capture_filter(
    SCShareableContent *content, uint32_t windowID, CGRect rect,
    SCStreamConfiguration *configuration, NSString **failure)
    API_AVAILABLE(macos(13.0)) {
  SCDisplay *display = nil;
  for (SCDisplay *candidate in content.displays) {
    if (CGRectContainsRect(candidate.frame, rect)) {
      display = candidate;
      break;
    }
  }
  if (!display) {
    if (failure) *failure = @"截图区域已超出屏幕范围，请重新选择。";
    return nil;
  }

  SCContentFilter *filter = nil;
  if (windowID != 0) {
    for (SCWindow *window in content.windows) {
      if (window.windowID == windowID) {
        filter = [[SCContentFilter alloc] initWithDisplay:display
                                        includingWindows:@[window]];
        break;
      }
    }
    // Never substitute another application's window when the target closes.
    if (!filter) {
      if (failure) *failure = @"所选窗口已关闭，请重新选择。";
      return nil;
    }
  } else {
    NSArray *excluded = @[];
    pid_t ownPID = NSProcessInfo.processInfo.processIdentifier;
    for (SCRunningApplication *app in content.applications) {
      if (app.processID == ownPID) {
        excluded = @[app];
        break;
      }
    }
    filter = [[SCContentFilter alloc] initWithDisplay:display
                               excludingApplications:excluded exceptingWindows:@[]];
  }

  CGFloat scale = 0;
  if (@available(macOS 14.0, *)) {
    scale = filter.pointPixelScale;
  }
  if (!isfinite(scale) || scale <= 0) {
    for (NSScreen *screen in NSScreen.screens) {
      NSNumber *number = screen.deviceDescription[@"NSScreenNumber"];
      if (number.unsignedIntValue == display.displayID) {
        scale = screen.backingScaleFactor;
        break;
      }
    }
  }
  EtchCaptureGeometry geometry;
  if (!etch_capture_geometry(display.frame, rect, scale, &geometry)) {
    if (failure) *failure = @"无法确定截图区域的像素尺寸，请重新选择。";
    return nil;
  }
  configuration.sourceRect = geometry.sourceRect;
  configuration.width = geometry.width;
  configuration.height = geometry.height;
  configuration.pixelFormat = kCVPixelFormatType_32BGRA;
  configuration.colorSpaceName = kCGColorSpaceSRGB;
  configuration.showsCursor = NO;
  configuration.scalesToFit = NO;
  if (@available(macOS 14.0, *)) {
    configuration.preservesAspectRatio = YES;
  }
  return filter;
}

int32_t etch_capture_rect_rgba(double x, double y, double width, double height,
                               EtchCaptureResult *result) {
  if (result == NULL) {
    return -1;
  }
  memset(result, 0, sizeof(*result));
  if (@available(macOS 15.2, *)) {
    @autoreleasepool {
      NSError *content_error = nil;
      SCShareableContent *content =
          etch_shareable_content_sync(YES, &content_error);
      if (content == nil) {
        result->error = copy_error(
            content_error.localizedDescription
                ?: @"Timed out while preparing ScreenCaptureKit");
        return -1;
      }

      SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
      NSString *failure = nil;
      SCContentFilter *filter = etch_capture_filter(
          content, 0, CGRectMake(x, y, width, height), configuration, &failure);
      if (filter == nil) {
        result->error = copy_error(failure);
        return -1;
      }
      NSError *capture_error = nil;
      if (!etch_capture_sck_rgba(filter, configuration, result, &capture_error)) {
        result->error = copy_error(capture_error.localizedDescription
                                       ?: @"ScreenCaptureKit returned no image");
        return -1;
      }
      return 0;
    }
  }

  result->error = copy_error(@"ScreenCaptureKit single-frame capture requires macOS 15.2");
  return -2;
}

static int32_t etch_capture_image_result(CGImageRef image,
                                         EtchCaptureResult *result) {
  if (result == NULL) {
    if (image != NULL) CGImageRelease(image);
    return -1;
  }
  memset(result, 0, sizeof(*result));
  if (image == NULL) {
    result->error = copy_error(@"Window-list screenshot returned no image");
    return -1;
  }
  size_t pixel_width = CGImageGetWidth(image);
  size_t pixel_height = CGImageGetHeight(image);
  size_t bytes_per_row = pixel_width * 4;
  if (pixel_width == 0 || pixel_height == 0 || pixel_width > UINT32_MAX ||
      pixel_height > UINT32_MAX ||
      pixel_width > SIZE_MAX / pixel_height / 4) {
    CGImageRelease(image);
    result->error = copy_error(@"Invalid live screenshot dimensions");
    return -1;
  }
  uint8_t *pixels = malloc(pixel_height * bytes_per_row);
  CGBitmapInfo bitmap_info =
      kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big;
  CGContextRef context =
      CGBitmapContextCreate(pixels, pixel_width, pixel_height, 8, bytes_per_row,
                            etch_srgb_space(), bitmap_info);
  if (pixels == NULL || context == NULL) {
    free(pixels);
    if (context != NULL) {
      CGContextRelease(context);
    }
    CGImageRelease(image);
    result->error = copy_error(@"Unable to allocate live screenshot buffer");
    return -1;
  }
  CGContextSetBlendMode(context, kCGBlendModeCopy);
  CGContextDrawImage(context, CGRectMake(0, 0, pixel_width, pixel_height),
                     image);
  CGContextRelease(context);
  CGImageRelease(image);
  result->pixels = pixels;
  result->length = pixel_height * bytes_per_row;
  result->width = (uint32_t)pixel_width;
  result->height = (uint32_t)pixel_height;
  return 0;
}

int32_t etch_capture_rect_below_window_rgba(double x, double y, double width,
                                            double height,
                                            uint32_t below_window,
                                            EtchCaptureResult *result) {
  CGImageRef image = CGWindowListCreateImage(
      CGRectMake(x, y, width, height),
      below_window == 0 ? kCGWindowListOptionOnScreenOnly
                        : kCGWindowListOptionOnScreenBelowWindow,
      below_window == 0 ? kCGNullWindowID : (CGWindowID)below_window,
      kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution);
  return etch_capture_image_result(image, result);
}

int32_t etch_capture_rect_window_rgba(uint32_t window_id, double x, double y,
                                      double width, double height,
                                      EtchCaptureResult *result) {
  if (result == NULL) {
    return -1;
  }
  memset(result, 0, sizeof(*result));
  if (window_id == 0) {
    return etch_capture_image_result(NULL, result);
  }
  if (@available(macOS 15.2, *)) {
    @autoreleasepool {
      NSError *content_error = nil;
      // Bypass cache so newly opened or moved windows are always found accurately.
      SCShareableContent *content =
          etch_shareable_content_sync(NO, &content_error);
      SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
      SCContentFilter *filter = etch_capture_filter(
          content, window_id, CGRectMake(x, y, width, height), configuration, NULL);
      if (filter != nil && etch_capture_sck_rgba(filter, configuration, result, NULL)) {
        return 0;
      }
    }
  }
  NSArray<NSNumber *> *windows = @[ @(window_id) ];
  CGImageRef image = CGWindowListCreateImageFromArray(
      CGRectMake(x, y, width, height), (__bridge CFArrayRef)windows,
      kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution);
  return etch_capture_image_result(image, result);
}

int32_t etch_capture_rect_live_rgba(double x, double y, double width,
                                    double height,
                                    EtchCaptureResult *result) {
  CGImageRef image = CGWindowListCreateImage(
      CGRectMake(x, y, width, height), kCGWindowListOptionOnScreenOnly,
      kCGNullWindowID,
      kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution);
  return etch_capture_image_result(image, result);
}

uint32_t etch_top_own_window_id(void) {
  CFArrayRef windows = CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
      kCGNullWindowID);
  if (windows == NULL) {
    return 0;
  }
  pid_t own_pid = NSProcessInfo.processInfo.processIdentifier;
  int32_t highest_layer = INT32_MIN;
  uint32_t top_window = 0;
  for (NSDictionary *window in (__bridge_transfer NSArray *)windows) {
    NSNumber *pid = window[(__bridge NSString *)kCGWindowOwnerPID];
    NSNumber *number = window[(__bridge NSString *)kCGWindowNumber];
    NSNumber *layer = window[(__bridge NSString *)kCGWindowLayer];
    NSNumber *alpha = window[(__bridge NSString *)kCGWindowAlpha];
    if (pid.intValue == own_pid && number.unsignedIntValue != 0 &&
        alpha.doubleValue > 0 && layer.intValue >= highest_layer) {
      highest_layer = layer.intValue;
      top_window = number.unsignedIntValue;
    }
  }
  return top_window;
}

int32_t etch_capture_region_signature(double x, double y, double width,
                                      double height, uint64_t *signature,
                                      char **error) {
  if (signature == NULL || width < 2 || height < 2) {
    if (error != NULL) {
      *error = copy_error(@"Invalid probe arguments");
    }
    return -1;
  }
  *signature = 0;
  CGImageRef image = CGWindowListCreateImage(
      CGRectMake(x, y, width, height), kCGWindowListOptionOnScreenOnly,
      kCGNullWindowID,
      kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution);
  if (image == NULL) {
    if (error != NULL) {
      *error = copy_error(@"Unable to read screen probe");
    }
    return -2;
  }
  const size_t sample_width = 32;
  const size_t sample_height = 32;
  uint8_t pixels[32 * 32 * 4];
  CGContextRef context = CGBitmapContextCreate(
      pixels, sample_width, sample_height, 8, sample_width * 4,
      etch_srgb_space(),
      kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  if (context == NULL) {
    CGImageRelease(image);
    if (error != NULL) {
      *error = copy_error(@"Unable to create probe context");
    }
    return -3;
  }
  CGContextSetInterpolationQuality(context, kCGInterpolationLow);
  CGContextDrawImage(context, CGRectMake(0, 0, sample_width, sample_height),
                     image);
  CGImageRelease(image);
  CGContextRelease(context);

  uint64_t hash = UINT64_C(1469598103934665603);
  for (size_t index = 0; index < sizeof(pixels); index++) {
    hash ^= pixels[index];
    hash *= UINT64_C(1099511628211);
  }
  *signature = hash;
  return 0;
}

void etch_capture_result_free(EtchCaptureResult *result) {
  if (result == NULL) {
    return;
  }
  free(result->pixels);
  free(result->error);
  result->pixels = NULL;
  result->error = NULL;
  result->length = 0;
  result->width = 0;
  result->height = 0;
}

void etch_capture_error_free(char *error) { free(error); }

int32_t etch_external_app_tracker_start(void) {
  __block BOOL started = NO;
  void (^start)(void) = ^{
    NSWorkspace *workspace = NSWorkspace.sharedWorkspace;
    NSRunningApplication *current = workspace.frontmostApplication;
    if (current != nil &&
        current.processIdentifier != NSProcessInfo.processInfo.processIdentifier) {
      atomic_store_explicit(&etch_last_external_app_pid,
                            current.processIdentifier, memory_order_relaxed);
    }
    if (etch_application_observer == nil) {
      etch_application_observer = [workspace.notificationCenter
          addObserverForName:NSWorkspaceDidActivateApplicationNotification
                      object:nil
                       queue:NSOperationQueue.mainQueue
                  usingBlock:^(NSNotification *notification) {
                    NSRunningApplication *application =
                        notification.userInfo[NSWorkspaceApplicationKey];
                    pid_t pid = application.processIdentifier;
                    if (pid > 0 &&
                        pid != NSProcessInfo.processInfo.processIdentifier) {
                      atomic_store_explicit(&etch_last_external_app_pid, pid,
                                            memory_order_relaxed);
                    }
                  }];
    }
    started = etch_application_observer != nil;
  };
  if ([NSThread isMainThread]) {
    start();
  } else {
    dispatch_sync(dispatch_get_main_queue(), start);
  }
  return started ? 0 : -1;
}

int32_t etch_last_external_app_pid_read(void) {
  return atomic_load_explicit(&etch_last_external_app_pid,
                              memory_order_relaxed);
}

int32_t etch_frontmost_external_window_pid(void) {
  CFArrayRef window_list = CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
      kCGNullWindowID);
  if (window_list == NULL) {
    return 0;
  }
  pid_t own_pid = NSProcessInfo.processInfo.processIdentifier;
  int32_t result = 0;
  for (NSDictionary *window in (__bridge_transfer NSArray *)window_list) {
    NSNumber *pid_number = window[(__bridge NSString *)kCGWindowOwnerPID];
    NSNumber *layer_number = window[(__bridge NSString *)kCGWindowLayer];
    NSNumber *alpha_number = window[(__bridge NSString *)kCGWindowAlpha];
    NSDictionary *bounds = window[(__bridge NSString *)kCGWindowBounds];
    if (pid_number == nil || layer_number.integerValue != 0 ||
        alpha_number.doubleValue <= 0) {
      continue;
    }
    pid_t pid = pid_number.intValue;
    CGFloat window_width = [bounds[@"Width"] doubleValue];
    CGFloat window_height = [bounds[@"Height"] doubleValue];
    if (pid != own_pid && pid > 0 && window_width >= 100 &&
        window_height >= 100) {
      result = pid;
      break;
    }
  }
  return result;
}

static BOOL etch_is_system_overlay(NSString *bundle_id) {
  if (bundle_id == nil) {
    return NO;
  }
  static NSSet<NSString *> *system_overlays = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    system_overlays = [NSSet setWithObjects:
        @"com.apple.dock", @"com.apple.WindowManager",
        @"com.apple.controlcenter", @"com.apple.systemuiserver",
        @"com.apple.notificationcenterui", @"com.apple.CoreServicesUIAgent",
        nil];
  });
  return [system_overlays containsObject:bundle_id];
}

int32_t etch_window_owner_pid_at_point(double x, double y) {
  CFArrayRef window_list = CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
      kCGNullWindowID);
  if (window_list == NULL) {
    return 0;
  }
  CGPoint point = CGPointMake(x, y);
  pid_t own_pid = NSProcessInfo.processInfo.processIdentifier;
  for (NSDictionary *window in (__bridge_transfer NSArray *)window_list) {
    NSNumber *pid_number = window[(__bridge NSString *)kCGWindowOwnerPID];
    NSNumber *alpha_number = window[(__bridge NSString *)kCGWindowAlpha];
    NSDictionary *bounds = window[(__bridge NSString *)kCGWindowBounds];
    if (pid_number == nil || alpha_number.doubleValue <= 0.01 || bounds == nil) {
      continue;
    }
    pid_t pid = pid_number.intValue;
    NSRunningApplication *application =
        [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *bundle_id = application.bundleIdentifier;
    if (etch_is_system_overlay(bundle_id)) {
      continue;
    }
    CGRect frame = CGRectMake(
        [bounds[@"X"] doubleValue], [bounds[@"Y"] doubleValue],
        [bounds[@"Width"] doubleValue], [bounds[@"Height"] doubleValue]);
    if (pid > 0 && pid != own_pid && CGRectContainsPoint(frame, point)) {
      return pid;
    }
  }
  return 0;
}

uint32_t etch_window_id_at_point(double x, double y) {
  CFArrayRef window_list = CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
      kCGNullWindowID);
  if (window_list == NULL) {
    return 0;
  }
  CGPoint point = CGPointMake(x, y);
  pid_t own_pid = NSProcessInfo.processInfo.processIdentifier;
  for (NSDictionary *window in (__bridge_transfer NSArray *)window_list) {
    NSNumber *pid_number = window[(__bridge NSString *)kCGWindowOwnerPID];
    NSNumber *window_number = window[(__bridge NSString *)kCGWindowNumber];
    NSNumber *alpha_number = window[(__bridge NSString *)kCGWindowAlpha];
    NSDictionary *bounds = window[(__bridge NSString *)kCGWindowBounds];
    if (pid_number == nil || window_number.unsignedIntValue == 0 ||
        alpha_number.doubleValue <= 0.01 || bounds == nil) {
      continue;
    }
    pid_t pid = pid_number.intValue;
    if (pid == own_pid) {
      continue;
    }
    NSRunningApplication *application =
        [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (etch_is_system_overlay(application.bundleIdentifier)) {
      continue;
    }
    CGRect frame = CGRectMake(
        [bounds[@"X"] doubleValue], [bounds[@"Y"] doubleValue],
        [bounds[@"Width"] doubleValue], [bounds[@"Height"] doubleValue]);
    if (CGRectContainsPoint(frame, point)) {
      return window_number.unsignedIntValue;
    }
  }
  return 0;
}

int32_t etch_capture_target_at_point(double x, double y, int32_t preferred_pid,
                                     int32_t *owner_pid, uint32_t *window_id) {
  return etch_capture_target_with_bounds(x, y, preferred_pid, owner_pid,
                                         window_id, NULL);
}

int32_t etch_capture_target_with_bounds(double x, double y, int32_t preferred_pid,
                                        int32_t *owner_pid, uint32_t *window_id,
                                        CGRect *window_bounds) {
  if (owner_pid == NULL || window_id == NULL) {
    return -1;
  }
  *owner_pid = 0;
  *window_id = 0;
  CFArrayRef window_list = CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
      kCGNullWindowID);
  if (window_list == NULL) {
    return 0;
  }
  CGPoint point = CGPointMake(x, y);
  pid_t own_pid = NSProcessInfo.processInfo.processIdentifier;
  NSArray<NSDictionary *> *windows =
      (__bridge_transfer NSArray *)window_list;
  for (int pass = 0; pass < 2; pass++) {
    for (NSDictionary *window in windows) {
      NSNumber *pid_number = window[(__bridge NSString *)kCGWindowOwnerPID];
      NSNumber *window_number = window[(__bridge NSString *)kCGWindowNumber];
      NSNumber *layer_number = window[(__bridge NSString *)kCGWindowLayer];
      NSNumber *alpha_number = window[(__bridge NSString *)kCGWindowAlpha];
      NSDictionary *bounds = window[(__bridge NSString *)kCGWindowBounds];
      if (pid_number == nil || window_number.unsignedIntValue == 0 ||
          layer_number == nil || alpha_number.doubleValue <= 0.01 ||
          bounds == nil) {
        continue;
      }
      pid_t pid = pid_number.intValue;
      NSInteger layer = layer_number.integerValue;
      CGFloat width = [bounds[@"Width"] doubleValue];
      CGFloat height = [bounds[@"Height"] doubleValue];
      if (pid <= 0 || pid == own_pid || layer < 0 || layer > 3 ||
          width < 120 || height < 120 ||
          (pass == 0 && pid != preferred_pid)) {
        continue;
      }
      NSRunningApplication *application =
          [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
      if (etch_is_system_overlay(application.bundleIdentifier)) {
        continue;
      }
      CGRect frame = CGRectMake(
          [bounds[@"X"] doubleValue], [bounds[@"Y"] doubleValue], width, height);
      if (CGRectContainsPoint(frame, point)) {
        *owner_pid = pid;
        *window_id = window_number.unsignedIntValue;
        if (window_bounds != NULL) *window_bounds = frame;
        return 1;
      }
    }
  }
  return 0;
}

static EtchScrollStreamHandle *etch_scroll_stream_start_modern(
    uint32_t target_window_id, double x, double y, double width, double height,
    uint32_t frames_per_second, EtchStreamFrameCallback callback,
    EtchStreamStoppedCallback stopped_callback, void *context, char **error)
    API_AVAILABLE(macos(13.0)) {
  if (callback == NULL || width < 2 || height < 2 || error == NULL) {
    if (error != NULL) {
      *error = copy_error(@"Invalid scroll stream arguments");
    }
    return NULL;
  }
  *error = NULL;

  NSError *content_error = nil;
  SCShareableContent *content =
      etch_shareable_content_sync(target_window_id == 0, &content_error);
  if (content == nil) {
    *error = copy_error(content_error.localizedDescription
                            ?: @"Unable to prepare ScreenCaptureKit stream");
    return NULL;
  }

  SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
  NSString *failure = nil;
  SCContentFilter *filter = etch_capture_filter(
      content, target_window_id, CGRectMake(x, y, width, height), configuration, &failure);
  if (filter == nil) {
    *error = copy_error(failure);
    return NULL;
  }
  configuration.minimumFrameInterval = CMTimeMake(
      1, (int32_t)(frames_per_second == 0 ? 30 : MIN(frames_per_second, 60)));
  // Low-rate scrolling keeps only the latest sample in the consumer.
  configuration.queueDepth = frames_per_second > 0 && frames_per_second <= 15 ? 3 : 8;
  if (@available(macOS 15.0, *)) {
    configuration.showMouseClicks = NO;
  }
  if (@available(macOS 14.0, *)) {
    configuration.streamName = @"Etch scroll capture";
  }

  EtchRegionFrameOutput *output = [[EtchRegionFrameOutput alloc] init];
  output.sample_queue = dispatch_queue_create(
      "com.etch.screenshot.scroll-stream", DISPATCH_QUEUE_SERIAL);
  dispatch_queue_set_specific(output.sample_queue, &etch_sample_queue_key,
                              (__bridge void *)output, NULL);
  output.callback = callback;
  output.stopped_callback = NULL;
  output.callback_context = context;
  output.stream = [[SCStream alloc] initWithFilter:filter
                                     configuration:configuration
                                          delegate:output];
  NSError *output_error = nil;
  if (![output.stream addStreamOutput:output
                                type:SCStreamOutputTypeScreen
                  sampleHandlerQueue:output.sample_queue
                               error:&output_error]) {
    *error = copy_error(output_error.localizedDescription
                            ?: @"Unable to add ScreenCaptureKit output");
    output.stream = nil;
    return NULL;
  }

  __block NSError *start_error = nil;
  dispatch_semaphore_t started = dispatch_semaphore_create(0);
  [output.stream startCaptureWithCompletionHandler:^(NSError *capture_error) {
    start_error = capture_error;
    dispatch_semaphore_signal(started);
  }];
  const BOOL timed_out =
      dispatch_semaphore_wait(
          started, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC)) != 0;
  // Only read `start_error` when the semaphore was signaled (happens-before);
  // touching it after a timeout would race with a late completion handler.
  if (timed_out || start_error != nil) {
    *error = copy_error(
        timed_out ? @"Timed out while starting ScreenCaptureKit"
                  : (start_error.localizedDescription
                         ?: @"Unable to start ScreenCaptureKit stream"));
    output.accepts_frames = NO;
    [output.stream stopCaptureWithCompletionHandler:nil];
    [output.stream removeStreamOutput:output
                                 type:SCStreamOutputTypeScreen
                                error:nil];
    output.stream = nil;
    return NULL;
  }

  // Publish callbacks only after all fallible setup. The Swift sink is
  // unretained and may disappear the instant a failed start returns.
  EtchScrollStreamHandle *handle = calloc(1, sizeof(*handle));
  if (handle == NULL) {
    [output.stream stopCaptureWithCompletionHandler:nil];
    [output.stream removeStreamOutput:output type:SCStreamOutputTypeScreen error:nil];
    output.stream = nil;
    *error = copy_error(@"Unable to allocate scroll stream handle");
    return NULL;
  }
  handle->object = (__bridge_retained void *)output;
  os_unfair_lock_lock(&output->_callback_lock);
  if (atomic_load_explicit(&output->_stream_stopped, memory_order_acquire)) {
    // The system can stop the stream between startCapture and publication.
    // Forward the original code exactly once, including a user stop (-3817).
    NSError *early_error = output->_stop_error;
    os_unfair_lock_unlock(&output->_callback_lock);
    if (stopped_callback != NULL) {
      stopped_callback((int32_t)early_error.code,
                       early_error.localizedDescription.UTF8String, context);
    }
  } else {
    output.stopped_callback = stopped_callback;
    output.accepts_frames = YES;
    os_unfair_lock_unlock(&output->_callback_lock);
    // Preserve delivery order without suspending the capture queue. Stop
    // disables callbacks before draining this same serial queue.
    dispatch_async(output.sample_queue, ^{ [output publishFrames]; });
  }
  return handle;
}

EtchScrollStreamHandle *etch_scroll_stream_start(
    double x, double y, double width, double height, uint32_t frames_per_second,
    EtchStreamFrameCallback callback, EtchStreamStoppedCallback stopped_callback,
    void *context, char **error) {
  if (@available(macOS 13.0, *)) {
    return etch_scroll_stream_start_modern(0, x, y, width, height,
                                           frames_per_second, callback,
                                           stopped_callback, context, error);
  }
  if (error != NULL) {
    *error = copy_error(@"ScreenCaptureKit streaming requires macOS 13");
  }
  return NULL;
}

EtchScrollStreamHandle *etch_scroll_stream_start_window(
    uint32_t window_id, double x, double y, double width, double height,
    uint32_t frames_per_second, EtchStreamFrameCallback callback,
    EtchStreamStoppedCallback stopped_callback, void *context, char **error) {
  if (@available(macOS 13.0, *)) {
    return etch_scroll_stream_start_modern(window_id, x, y, width, height,
                                           frames_per_second, callback,
                                           stopped_callback, context, error);
  }
  if (error != NULL) {
    *error = copy_error(@"ScreenCaptureKit streaming requires macOS 13");
  }
  return NULL;
}

void etch_scroll_stream_stop(EtchScrollStreamHandle *handle) {
  if (handle == NULL || handle->object == NULL) {
    return;
  }
  EtchRegionFrameOutput *output =
      (__bridge_transfer EtchRegionFrameOutput *)handle->object;
  handle->object = NULL;
  os_unfair_lock_lock(&output->_callback_lock);
  output.accepts_frames = NO;
  output.stopped_callback = NULL;
  os_unfair_lock_unlock(&output->_callback_lock);
  // The output callback context points at an unretained Swift sink. Drain the
  // serial sample queue before releasing the output so an already enqueued
  // callback cannot retain a dangling context pointer.
  if (dispatch_get_specific(&etch_sample_queue_key) != (__bridge void *)output) {
    dispatch_sync(output.sample_queue, ^{});
  }
  SCStream *stream = output.stream;
  output.stream = nil;
  // No Swift callbacks remain. Keep the stream alive while stopping, without
  // blocking the main thread for the former two-second timeout.
  if (!atomic_load_explicit(&output->_stream_stopped, memory_order_acquire)) {
    [stream stopCaptureWithCompletionHandler:^(__unused NSError *capture_error) {
      [stream removeStreamOutput:output type:SCStreamOutputTypeScreen error:nil];
    }];
  } else {
    [stream removeStreamOutput:output type:SCStreamOutputTypeScreen error:nil];
  }
  free(handle);
}

bool etch_request_scroll_accessibility(void) {
  NSDictionary *options = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES};
  return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
}

static CGPoint etch_scroll_event_location(NSEvent *event) {
  CGEventRef scrollEvent = event.CGEvent;
  if (scrollEvent != NULL) {
    return CGEventGetLocation(scrollEvent);
  }
  NSPoint location = NSEvent.mouseLocation;
  NSScreen *primary = NSScreen.screens.firstObject;
  return CGPointMake(location.x, NSMaxY(primary.frame) - location.y);
}

int32_t etch_scroll_monitor_start(void) {
  __block BOOL started = NO;
  void (^start)(void) = ^{
    if (etch_scroll_monitor == nil) {
      etch_scroll_monitor =
          [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskScrollWheel
                                                handler:^(NSEvent *event) {
                                                  double deltaY =
                                                      event.scrollingDeltaY;
                                                  double deltaX =
                                                      event.scrollingDeltaX;
                                                  if (fabs(deltaY) < 0.5 ||
                                                      fabs(deltaY) <
                                                          fabs(deltaX)) {
                                                    return;
                                                  }
                                                  os_unfair_lock_lock(&etch_scroll_region_lock);
                                                  BOOL has_region = etch_scroll_region_is_set;
                                                  NSRect region = etch_scroll_region;
                                                  os_unfair_lock_unlock(&etch_scroll_region_lock);
                                                  if (has_region) {
                                                    CGPoint quartzLocation =
                                                        etch_scroll_event_location(event);
                                                    if (!NSPointInRect(
                                                            quartzLocation,
                                                            NSInsetRect(
                                                                region,
                                                                -32, -32))) {
                                                      return;
                                                    }
                                                  }
                                                  atomic_fetch_add_explicit(
                                                      &etch_scroll_event_count, 1,
                                                      memory_order_relaxed);
                                                  if (!event.hasPreciseScrollingDeltas) {
                                                    deltaY *= 18.0;
                                                  }
                                                  atomic_fetch_add_explicit(
                                                      &etch_scroll_distance_millipoints,
                                                      (int64_t)llround(deltaY * 1000.0),
                                                      memory_order_relaxed);
                                                }];
    }
    started = etch_scroll_monitor != nil;
  };
  if ([NSThread isMainThread]) {
    start();
  } else {
    dispatch_sync(dispatch_get_main_queue(), start);
  }
  return started ? 0 : -1;
}

void etch_scroll_monitor_set_region(double x, double y, double width,
                                    double height) {
  os_unfair_lock_lock(&etch_scroll_region_lock);
  etch_scroll_region =
      NSMakeRect(x, y, MAX(width, 0), MAX(height, 0));
  etch_scroll_region_is_set =
      width > 0 && height > 0;
  os_unfair_lock_unlock(&etch_scroll_region_lock);
}

uint64_t etch_scroll_event_count_read(void) {
  return atomic_load_explicit(&etch_scroll_event_count, memory_order_relaxed);
}

int64_t etch_scroll_distance_millipoints_read(void) {
  return atomic_load_explicit(&etch_scroll_distance_millipoints,
                              memory_order_relaxed);
}

void etch_scroll_monitor_reset(void) {
  atomic_store_explicit(&etch_scroll_event_count, 0, memory_order_relaxed);
  atomic_store_explicit(&etch_scroll_distance_millipoints, 0,
                        memory_order_relaxed);
}

void etch_scroll_monitor_stop(void) {
  void (^stop)(void) = ^{
    if (etch_scroll_monitor != nil) {
      [NSEvent removeMonitor:etch_scroll_monitor];
      etch_scroll_monitor = nil;
    }
  };
  if ([NSThread isMainThread]) {
    stop();
  } else {
    dispatch_sync(dispatch_get_main_queue(), stop);
  }
}
