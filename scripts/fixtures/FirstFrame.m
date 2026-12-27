// Synthetic sample-order regression. Use the actual private output class
// without exposing test entry points from the library.
#import "../../native/NativeSupport/etch_capture.m"
#include <assert.h>

typedef struct { int calls, last; } Results;
static void receive(uint8_t *p, size_t len, uint32_t w, uint32_t h, void *ctx) {
  Results *result = ctx;
  assert(len == 4 * 8 * 4 && w == 8 && h == 4 && p[1] == 0 && p[2] == 0);
  result->calls++;
  result->last = p[0];
  free(p);
}

static unsigned released;
static void release_pixels(void *ctx, const void *data) {
  free((void *)data);
  ++released;
}

static void submit(EtchRegionFrameOutput *output, int red, BOOL complete) {
  CVPixelBufferRef pixels = NULL;
  uint8_t *data = calloc(8 * 4, 4);
  assert(data != NULL);
  assert(CVPixelBufferCreateWithBytes(NULL, 8, 4, kCVPixelFormatType_32BGRA,
                                     data, 8 * 4, release_pixels, NULL,
                                     NULL, &pixels) == kCVReturnSuccess);
  assert(CVPixelBufferLockBaseAddress(pixels, 0) == kCVReturnSuccess);
  uint8_t *p = CVPixelBufferGetBaseAddress(pixels);
  memset(p, 0, 4 * CVPixelBufferGetBytesPerRow(pixels));
  p[2] = red;
  p[3] = 255;
  CVPixelBufferUnlockBaseAddress(pixels, 0);
  CMVideoFormatDescriptionRef fmt = NULL;
  CMSampleBufferRef sample = NULL;
  CMSampleTimingInfo timing = { kCMTimeInvalid, kCMTimeZero, kCMTimeInvalid };
  assert(CMVideoFormatDescriptionCreateForImageBuffer(NULL, pixels, &fmt) == noErr);
  assert(CMSampleBufferCreateReadyWithImageBuffer(NULL, pixels, fmt, &timing, &sample) == noErr);
  if (!complete) {
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
    NSMutableDictionary *info = (__bridge NSMutableDictionary *)CFArrayGetValueAtIndex(attachments, 0);
    info[SCStreamFrameInfoStatus] = @(SCFrameStatusIdle);
  }
  [output stream:output.stream didOutputSampleBuffer:sample ofType:SCStreamOutputTypeScreen];
  CFRelease(sample);
  CFRelease(fmt);
  CFRelease(pixels);
}

int main(void) {
  for (int i = 0; i < 100; ++i) @autoreleasepool {
    Results r = {0};
    EtchRegionFrameOutput *out = [EtchRegionFrameOutput new];
    out.callback = receive;
    out.callback_context = &r;
    submit(out, 10, YES);
    submit(out, 20, YES);
    submit(out, 25, NO);
    assert(r.calls == 0);
    out.accepts_frames = YES;
    [out publishFrames];
    assert(r.calls == 1 && r.last == 20);
    submit(out, 30, YES);
    assert(r.calls == 2 && r.last == 30);
    out.accepts_frames = NO;
    submit(out, 40, YES);
    assert(r.calls == 2);

    EtchRegionFrameOutput *cancelled = [EtchRegionFrameOutput new];
    cancelled.callback = receive;
    cancelled.callback_context = &r;
    submit(cancelled, 50, YES);
    [cancelled publishFrames];
    assert(r.calls == 2);
    EtchRegionFrameOutput *failed = [EtchRegionFrameOutput new];
    failed.callback = receive;
    failed.callback_context = &r;
    submit(failed, 60, YES);
    failed = nil;
    assert(r.calls == 2);
  }
  assert(released == 700);
  puts("100 cycles, 700 buffers released: startup, coalescing, normal delivery, stop, cancellation, failed start");
}
