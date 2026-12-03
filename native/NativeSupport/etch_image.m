// etch_image.m — ImageIO 流式 PNG 原子写入与剪贴板 PNG+TIFF 双格式输出
//
// 使用 `CGImageDestinationCreateWithURL` 直接流式编码至同目录临时文件后再原子替换，
// 避免超长滚动截图在内存中产生完整的中间 PNG `NSData` 峰值。

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static char *image_copy_error(NSString *message) {
  const char *utf8 = message.UTF8String;
  return utf8 == NULL ? NULL : strdup(utf8);
}

static CGColorSpaceRef shared_rgb_space(void) {
  static CGColorSpaceRef space = NULL;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    space = CGColorSpaceCreateDeviceRGB();
  });
  return space;
}

static BOOL checked_rgba_length(uint32_t width, uint32_t height,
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

static CGImageRef image_from_rgba(const uint8_t *rgba, size_t length,
                                  uint32_t width, uint32_t height,
                                  CGDataProviderRef *provider_out) {
  size_t required = 0;
  if (rgba == NULL || !checked_rgba_length(width, height, &required) ||
      length < required) {
    return NULL;
  }
  CGDataProviderRef provider =
      CGDataProviderCreateWithData(NULL, rgba, required, NULL);
  if (provider == NULL) {
    return NULL;
  }
  CGImageRef image = CGImageCreate(
      width, height, 8, 32, (size_t)width * 4, shared_rgb_space(),
      kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big, provider, NULL,
      false, kCGRenderingIntentDefault);
  if (provider_out != NULL) {
    *provider_out = provider;
  } else {
    CGDataProviderRelease(provider);
  }
  return image;
}

static NSData *encode_image_data(CGImageRef image, CFStringRef uti) {
  NSMutableData *buffer = [NSMutableData data];
  CGImageDestinationRef destination = CGImageDestinationCreateWithData(
      (__bridge CFMutableDataRef)buffer, uti, 1, NULL);
  if (destination == NULL) {
    return nil;
  }
  CGImageDestinationAddImage(destination, image, NULL);
  BOOL ok = CGImageDestinationFinalize(destination);
  CFRelease(destination);
  return ok && buffer.length > 0 ? buffer : nil;
}

int32_t etch_image_write_rgba_png(const char *path, const uint8_t *rgba,
                                  size_t length, uint32_t width,
                                  uint32_t height, char **error) {
  if (error != NULL) {
    *error = NULL;
  }
  size_t required = 0;
  if (path == NULL || rgba == NULL ||
      !checked_rgba_length(width, height, &required) || length < required) {
    if (error != NULL) {
      *error = image_copy_error(@"Invalid image arguments");
    }
    return -1;
  }

  @autoreleasepool {
    NSString *target_path = [NSString stringWithUTF8String:path];
    if (target_path == nil || target_path.length == 0) {
      if (error != NULL) {
        *error = image_copy_error(@"Invalid destination path");
      }
      return -1;
    }

    CGDataProviderRef provider = NULL;
    CGImageRef image = image_from_rgba(rgba, length, width, height, &provider);
    if (image == NULL) {
      if (provider != NULL) {
        CGDataProviderRelease(provider);
      }
      if (error != NULL) {
        *error = image_copy_error(@"Unable to create image from RGBA buffer");
      }
      return -2;
    }

    NSURL *target_url = [NSURL fileURLWithPath:target_path];
    NSURL *directory = [target_url URLByDeletingLastPathComponent];
    NSString *temp_name =
        [NSString stringWithFormat:@".etch-tmp-%@.png", NSUUID.UUID.UUIDString];
    NSURL *temp_url = [directory URLByAppendingPathComponent:temp_name];

    // Stream PNG directly to a sibling temp file via ImageIO, avoiding the
    // full in-memory NSBitmapImageRep + NSData copy of tall scroll captures.
    CGImageDestinationRef destination = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)temp_url, CFSTR("public.png"), 1, NULL);
    BOOL encoded = NO;
    if (destination != NULL) {
      CGImageDestinationAddImage(destination, image, NULL);
      encoded = CGImageDestinationFinalize(destination);
      CFRelease(destination);
    }
    CGImageRelease(image);
    CGDataProviderRelease(provider);

    if (!encoded) {
      [NSFileManager.defaultManager removeItemAtURL:temp_url error:nil];
      if (error != NULL) {
        *error = image_copy_error(@"Unable to encode or write PNG");
      }
      return -3;
    }

    NSError *replace_error = nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL moved = NO;
    if ([fm fileExistsAtPath:target_url.path]) {
      moved = [fm replaceItemAtURL:target_url
                     withItemAtURL:temp_url
                    backupItemName:nil
                           options:NSFileManagerItemReplacementUsingNewMetadataOnly
                  resultingItemURL:nil
                             error:&replace_error];
    } else {
      moved = [fm moveItemAtURL:temp_url toURL:target_url error:&replace_error];
    }
    if (!moved) {
      [fm removeItemAtURL:temp_url error:nil];
      if (error != NULL) {
        *error = image_copy_error(replace_error.localizedDescription
                                      ?: @"Unable to commit PNG file");
      }
      return -3;
    }
  }
  return 0;
}

int32_t etch_image_copy_rgba_to_pasteboard(const uint8_t *rgba, size_t length,
                                           uint32_t width, uint32_t height,
                                           char **error) {
  if (error != NULL) {
    *error = NULL;
  }
  size_t required = 0;
  if (rgba == NULL || !checked_rgba_length(width, height, &required) ||
      length < required) {
    if (error != NULL) {
      *error = image_copy_error(@"Unable to create clipboard image");
    }
    return -1;
  }

  // Encode PNG + TIFF off the main thread when called from a worker queue so
  // the pasteboard carries lossless PNG alongside TIFF for universal macOS
  // paste compatibility.
  NSData *png_data = nil;
  NSData *tiff_data = nil;
  @autoreleasepool {
    CGDataProviderRef provider = NULL;
    CGImageRef cg_image =
        image_from_rgba(rgba, length, width, height, &provider);
    if (cg_image == NULL) {
      if (provider != NULL) {
        CGDataProviderRelease(provider);
      }
      if (error != NULL) {
        *error = image_copy_error(@"Unable to create clipboard image");
      }
      return -1;
    }
    png_data = encode_image_data(cg_image, CFSTR("public.png"));
    tiff_data = encode_image_data(cg_image, CFSTR("public.tiff"));
    CGImageRelease(cg_image);
    CGDataProviderRelease(provider);
  }
  if (png_data == nil && tiff_data == nil) {
    if (error != NULL) {
      *error = image_copy_error(@"Unable to encode clipboard image");
    }
    return -1;
  }

  __block int32_t status = 0;
  void (^copy_image)(void) = ^{
    @autoreleasepool {
      NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
      NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
      BOOL attached = NO;
      if (png_data != nil) {
        attached = [item setData:png_data forType:NSPasteboardTypePNG] || attached;
      }
      if (tiff_data != nil) {
        attached = [item setData:tiff_data forType:NSPasteboardTypeTIFF] || attached;
      }
      [pasteboard clearContents];
      if (!attached || ![pasteboard writeObjects:@[ item ]]) {
        status = -2;
        if (error != NULL) {
          *error = image_copy_error(@"Unable to write image to pasteboard");
        }
      }
    }
  };
  if ([NSThread isMainThread]) {
    copy_image();
  } else {
    dispatch_sync(dispatch_get_main_queue(), copy_image);
  }
  return status;
}
