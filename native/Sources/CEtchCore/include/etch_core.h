#ifndef ETCH_CORE_H
#define ETCH_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct EtchDocumentHandle EtchDocumentHandle;
typedef struct EtchStitcherHandle EtchStitcherHandle;

typedef struct {
  uint8_t *data;
  size_t length;
  uint32_t width;
  uint32_t height;
} EtchNativeBuffer;

char *etch_core_version(void);
void etch_core_string_free(char *value);

/* Borrow tightly packed premultiplied RGBA for this call only. On success
   release output with etch_core_buffer_free. False requests ImageIO fallback. */
bool etch_core_clipboard_png(const uint8_t *rgba, size_t length,
                              uint32_t width, uint32_t height,
                              EtchNativeBuffer *output);

EtchDocumentHandle *etch_core_document_create(uint32_t width, uint32_t height,
                                              char **error);
void etch_core_document_free(EtchDocumentHandle *handle);
char *etch_core_document_json(EtchDocumentHandle *handle, char **error);
int32_t etch_core_document_add(EtchDocumentHandle *handle, const uint8_t *json,
                               size_t length, char **error);
int32_t etch_core_document_update(EtchDocumentHandle *handle,
                                  const uint8_t *json, size_t length,
                                  char **error);
int32_t etch_core_document_remove(EtchDocumentHandle *handle, const char *id,
                                  char **error);
int32_t etch_core_document_change_color(EtchDocumentHandle *handle, uint8_t red,
                                        uint8_t green, uint8_t blue,
                                        uint8_t alpha, char **error);
int32_t etch_core_document_undo(EtchDocumentHandle *handle, char **error);
int32_t etch_core_document_redo(EtchDocumentHandle *handle, char **error);
int32_t etch_core_document_resequence_step(EtchDocumentHandle *handle,
                                           const char *id, char **error);
uint32_t etch_core_debug_document(EtchDocumentHandle *handle);

EtchStitcherHandle *etch_core_stitcher_create(uint32_t width, uint32_t height,
                                              const uint8_t *rgba,
                                              size_t length, char **error);
/* 0 = unchanged, 1 = appended, 2 = lost overlap (trusted tail retained), 3 = awaiting confirmation,
   4 = unknown position (may request recovery), negative = error. */
int32_t etch_core_stitcher_push(EtchStitcherHandle *handle, const uint8_t *rgba,
                                size_t length, uint32_t width, uint32_t height,
                                char **error);
/* Owned legacy entry point consumes the buffer and returns only appended (1) or skipped (0). */
int32_t etch_core_stitcher_push_owned(EtchStitcherHandle *handle, uint8_t *rgba,
                                      size_t length, uint32_t width,
                                      uint32_t height, char **error);
int32_t etch_core_stitcher_resync(EtchStitcherHandle *handle,
                                  const uint8_t *rgba, size_t length,
                                  uint32_t width, uint32_t height,
                                  char **error);
int32_t etch_core_stitcher_append_with_delta(EtchStitcherHandle *handle,
                                             const uint8_t *rgba,
                                             size_t length, uint32_t width,
                                             uint32_t height, int32_t delta,
                                             char **error);
int32_t etch_core_stitcher_finish(EtchStitcherHandle *handle,
                                  EtchNativeBuffer *output, char **error);
int32_t etch_core_stitcher_preview(EtchStitcherHandle *handle,
                                   uint32_t max_width, uint32_t max_height,
                                   EtchNativeBuffer *output, char **error);
int32_t etch_core_stitcher_set_expected_delta(EtchStitcherHandle *handle,
                                              int32_t signed_delta,
                                              char **error);
uint32_t etch_core_stitcher_resync_count(EtchStitcherHandle *handle);
uint32_t etch_core_stitcher_matched_frame_count(EtchStitcherHandle *handle);
uint32_t etch_core_stitcher_output_height(EtchStitcherHandle *handle);
int32_t etch_core_stitcher_extending_up(EtchStitcherHandle *handle);
int32_t etch_core_stitcher_reached_output_limit(EtchStitcherHandle *handle);
int32_t etch_core_stitcher_last_match(EtchStitcherHandle *handle,
                                      uint32_t *delta, float *score);
void etch_core_stitcher_free(EtchStitcherHandle *handle);
void etch_core_buffer_free(EtchNativeBuffer *buffer);

#ifdef __cplusplus
}
#endif

#endif
