#ifndef ETCH_NATIVE_SUPPORT_H
#define ETCH_NATIVE_SUPPORT_H

#include <CoreGraphics/CGGeometry.h>
#include <CoreGraphics/CGImage.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
  uint8_t *pixels;
  size_t length;
  uint32_t width;
  uint32_t height;
  char *error;
} EtchCaptureResult;

// Both input rectangles use Quartz desktop points. The output rectangle
// is in display-local points. Width and height are integral physical pixels.
typedef struct {
  CGRect sourceRect;
  uint32_t width;
  uint32_t height;
} EtchCaptureGeometry;

bool etch_capture_geometry(CGRect display, CGRect selection, double scale,
                           EtchCaptureGeometry *geometry);

typedef struct EtchScrollStreamHandle EtchScrollStreamHandle;

// The recipient owns the malloc-allocated pixels and releases them with free.
typedef void (*EtchStreamFrameCallback)(uint8_t *pixels, size_t length,
                                        uint32_t width, uint32_t height,
                                        void *context);

typedef void (*EtchStreamStoppedCallback)(int32_t error_code,
                                          const char *message, void *context);

typedef void (*EtchOverlayActionCallback)(int32_t action, double x, double y,
                                          double width, double height,
                                          void *context);

enum {
  ETCH_OVERLAY_CANCEL = 0,
  ETCH_OVERLAY_CONFIRM = 1,
  ETCH_OVERLAY_SCROLL = 2,
};

int32_t etch_capture_rect_rgba(double x, double y, double width, double height,
                               EtchCaptureResult *result);
int32_t etch_capture_rect_below_window_rgba(double x, double y, double width,
                                            double height,
                                            uint32_t below_window,
                                            EtchCaptureResult *result);
int32_t etch_capture_rect_window_rgba(uint32_t window_id, double x, double y,
                                      double width, double height,
                                      EtchCaptureResult *result);
int32_t etch_capture_rect_live_rgba(double x, double y, double width,
                                    double height, EtchCaptureResult *result);
uint32_t etch_top_own_window_id(void);
int32_t etch_capture_region_signature(double x, double y, double width,
                                      double height, uint64_t *signature,
                                      char **error);
void etch_capture_result_free(EtchCaptureResult *result);
void etch_capture_error_free(char *error);
bool etch_request_scroll_accessibility(void);
int32_t etch_scroll_monitor_start(void);
void etch_scroll_monitor_set_region(double x, double y, double width, double height);
uint64_t etch_scroll_event_count_read(void);
int64_t etch_scroll_distance_millipoints_read(void);
void etch_scroll_monitor_reset(void);
void etch_scroll_monitor_stop(void);
int32_t etch_external_app_tracker_start(void);
int32_t etch_last_external_app_pid_read(void);
int32_t etch_frontmost_external_window_pid(void);
int32_t etch_window_owner_pid_at_point(double x, double y);
uint32_t etch_window_id_at_point(double x, double y);
int32_t etch_capture_target_at_point(double x, double y, int32_t preferred_pid,
                                     int32_t *owner_pid, uint32_t *window_id);
int32_t etch_capture_target_with_bounds(double x, double y, int32_t preferred_pid,
                                        int32_t *owner_pid, uint32_t *window_id,
                                        CGRect *window_bounds);

EtchScrollStreamHandle *etch_scroll_stream_start(
    double x, double y, double width, double height, uint32_t frames_per_second,
    EtchStreamFrameCallback callback, EtchStreamStoppedCallback stopped_callback,
    void *context, char **error);
EtchScrollStreamHandle *etch_scroll_stream_start_window(
    uint32_t window_id, double x, double y, double width, double height,
    uint32_t frames_per_second, EtchStreamFrameCallback callback,
    EtchStreamStoppedCallback stopped_callback, void *context, char **error);
void etch_scroll_stream_stop(EtchScrollStreamHandle *handle);

// The overlay retains the immutable image. NULL is valid at install time
// while the asynchronous WindowServer snapshot is still in flight.
int32_t etch_overlay_install(void *owner_window, CGImageRef image,
                             bool scroll_intent, EtchOverlayActionCallback callback,
                             void *context, char **error);
int32_t etch_overlay_set_image(void *owner_window, CGImageRef image, char **error);
void etch_overlay_set_scroll_intent(void *owner_window, bool scroll_intent);
void etch_overlay_dismiss(void *owner_window);

int32_t etch_image_write_rgba_png(const char *path, const uint8_t *rgba,
                                  size_t length, uint32_t width,
                                  uint32_t height, char **error);
int32_t etch_image_copy_rgba_to_pasteboard(const uint8_t *rgba, size_t length,
                                           uint32_t width, uint32_t height,
                                           char **error);

#ifdef __cplusplus
}
#endif

#endif
