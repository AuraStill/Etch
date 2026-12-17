//! C ABI FFI 导出层，声明与 `native/Sources/CEtchCore/include/etch_core.h` 一一对应。
//!
//! 关键安全契约：
//! 1. 文档操作与拼接操作用 `catch_unwind` 将可展开的 Rust panic 转成 C 错误码；
//! 2. 所有 RGBA 维度计算均经 `checked_rgba_len` 校验，防止乘法溢出；
//! 3. `etch_core_stitcher_push_owned` 接收 C `malloc` 缓冲区后由 RAII `CMallocGuard` 负责以 C `free` 释放，
//!    绝不跨分配器移交给 Rust `Vec::from_raw_parts`。

#![allow(clippy::missing_safety_doc)]

// Pointer validity and ownership are documented by the matching declarations
// in `Sources/CEtchCore/include/etch_core.h`.
use std::{
    ffi::{c_char, c_void, CStr, CString},
    panic::{catch_unwind, AssertUnwindSafe},
    ptr, slice,
    sync::Mutex,
};

use image::RgbaImage;
use uuid::Uuid;

use crate::{
    domain::{Annotation, AnnotationDocument, AppError, Color},
    services::{stitch_service::FrameMatch, AnnotationService, ScrollStitcher},
};

extern "C" {
    fn free(ptr: *mut c_void);
}

/// Ensures C `malloc`-allocated pixel buffers passed across FFI are always
/// released via C `free` rather than Rust's allocator.
struct CMallocGuard(*mut u8);

impl Drop for CMallocGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` was allocated by C `malloc` and ownership was transferred
            // to this guard across `etch_core_stitcher_push_owned`.
            unsafe { free(self.0.cast::<c_void>()) };
        }
    }
}

pub struct NativeDocument {
    service: Mutex<AnnotationService>,
}

pub struct NativeStitcher {
    stitcher: Mutex<Option<ScrollStitcher>>,
}

#[repr(C)]
pub struct EtchNativeBuffer {
    pub data: *mut u8,
    pub length: usize,
    pub width: u32,
    pub height: u32,
}

impl EtchNativeBuffer {
    const fn empty() -> Self {
        Self {
            data: ptr::null_mut(),
            length: 0,
            width: 0,
            height: 0,
        }
    }

    fn from_image(image: RgbaImage) -> Self {
        let (width, height) = image.dimensions();
        Self::from_bytes(image.into_raw(), width, height)
    }

    fn from_bytes(bytes: Vec<u8>, width: u32, height: u32) -> Self {
        let mut bytes = bytes.into_boxed_slice();
        let length = bytes.len();
        let data = bytes.as_mut_ptr();
        std::mem::forget(bytes);
        Self {
            data,
            length,
            width,
            height,
        }
    }
}

fn error_message(error: &AppError) -> String {
    error.to_string()
}

unsafe fn write_error(target: *mut *mut c_char, message: impl AsRef<str>) {
    if target.is_null() {
        return;
    }
    let value = CString::new(message.as_ref()).unwrap_or_else(|_| c"Etch core error".to_owned());
    // SAFETY: Caller guarantees `target` is either null (checked above) or a valid, aligned
    // out-pointer that remains writable for the duration of the FFI call.
    unsafe { *target = value.into_raw() };
}

unsafe fn input_json<'a>(data: *const u8, length: usize) -> Result<&'a [u8], AppError> {
    if data.is_null() || length == 0 || length > isize::MAX as usize {
        return Err(AppError::InvalidArg("JSON 输入为空".to_owned()));
    }
    // SAFETY: Caller guarantees `data` is valid for reads of `length` contiguous bytes
    // for the duration of this FFI call.
    Ok(unsafe { slice::from_raw_parts(data, length) })
}

unsafe fn parse_uuid_arg(id: *const c_char, label: &str) -> Result<Uuid, AppError> {
    if id.is_null() {
        return Err(AppError::InvalidArg(format!("{label} ID 为空")));
    }
    // SAFETY: Caller guarantees non-null `id` points to a NUL-terminated C string.
    let text = unsafe { CStr::from_ptr(id) }
        .to_str()
        .map_err(|error| AppError::InvalidArg(error.to_string()))?;
    Uuid::parse_str(text).map_err(|error| AppError::InvalidArg(format!("无效{label} ID：{error}")))
}

unsafe fn document(handle: *mut NativeDocument) -> Result<&'static NativeDocument, AppError> {
    // SAFETY: Caller guarantees non-null `handle` was created by `etch_core_document_create`
    // and has not yet been freed by `etch_core_document_free`.
    unsafe { handle.as_ref() }.ok_or_else(|| AppError::InvalidArg("文档句柄为空".to_owned()))
}

unsafe fn stitcher(handle: *mut NativeStitcher) -> Result<&'static NativeStitcher, AppError> {
    // SAFETY: Caller guarantees non-null `handle` was created by `etch_core_stitcher_create`
    // and has not yet been freed by `etch_core_stitcher_free`.
    unsafe { handle.as_ref() }.ok_or_else(|| AppError::InvalidArg("拼接器句柄为空".to_owned()))
}

fn checked_rgba_len(width: u32, height: u32) -> Option<usize> {
    (width as usize)
        .checked_mul(height as usize)?
        .checked_mul(4)
        .filter(|&bytes| bytes <= isize::MAX as usize)
}

// Only opaque RGBA can go straight from a premultiplied CGContext to PNG.
// Leave unpremultiplication and color conversion for other images to ImageIO.
fn clipboard_png(rgba: &[u8], width: u32, height: u32) -> Option<Vec<u8>> {
    let (pixels, _) = rgba.as_chunks::<4>();
    if pixels.iter().any(|pixel| pixel[3] != 255) {
        return None;
    }
    let mut bytes = Vec::new();
    let mut encoder = png::Encoder::new(&mut bytes, width, height);
    encoder.set_color(png::ColorType::Rgba);
    encoder.set_depth(png::BitDepth::Eight);
    encoder.set_source_srgb(png::SrgbRenderingIntent::Perceptual);
    encoder.set_compression(png::Compression::Fast);
    encoder.set_filter(png::Filter::Paeth);
    let mut writer = encoder.write_header().ok()?;
    writer.write_image_data(rgba).ok()?;
    writer.finish().ok()?;
    Some(bytes)
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_clipboard_png(
    rgba: *const u8,
    length: usize,
    width: u32,
    height: u32,
    output: *mut EtchNativeBuffer,
) -> bool {
    // SAFETY: caller provides a writable out-parameter or null.
    let Some(output) = (unsafe { output.as_mut() }) else {
        return false;
    };
    *output = EtchNativeBuffer::empty();
    if rgba.is_null() || length == 0 || checked_rgba_len(width, height) != Some(length) {
        return false;
    }
    let result = catch_unwind(|| {
        // SAFETY: the caller keeps the checked input alive until return.
        let pixels = unsafe { slice::from_raw_parts(rgba, length) };
        clipboard_png(pixels, width, height)
            .map(|bytes| EtchNativeBuffer::from_bytes(bytes, width, height))
    });
    if let Ok(Some(buffer)) = result {
        *output = buffer;
        true
    } else {
        false
    }
}

unsafe fn decode_rgba_frame(
    rgba: *const u8,
    length: usize,
    width: u32,
    height: u32,
    label: &str,
) -> Result<RgbaImage, AppError> {
    let frame = unsafe { borrow_rgba_frame(rgba, length, width, height, label) }?;
    RgbaImage::from_raw(width, height, frame.into_raw().to_vec())
        .ok_or_else(|| AppError::InvalidArg(format!("{label}像素布局无效")))
}

// SAFETY: the caller keeps the pixel allocation alive and immutable for 'a.
unsafe fn borrow_rgba_frame<'a>(
    rgba: *const u8,
    length: usize,
    width: u32,
    height: u32,
    label: &str,
) -> Result<image::ImageBuffer<image::Rgba<u8>, &'a [u8]>, AppError> {
    if rgba.is_null() || width == 0 || height == 0 {
        return Err(AppError::InvalidArg(format!("{label}参数无效")));
    }
    let expected = checked_rgba_len(width, height)
        .ok_or_else(|| AppError::InvalidArg(format!("{label}像素长度无效")))?;
    if length != expected {
        return Err(AppError::InvalidArg(format!("{label}像素长度无效")));
    }
    // SAFETY: `rgba` is non-null and `length == expected` was validated without overflow;
    // caller guarantees the input buffer is readable for `length` bytes.
    let bytes = unsafe { slice::from_raw_parts(rgba, length) };
    image::ImageBuffer::from_raw(width, height, bytes)
        .ok_or_else(|| AppError::InvalidArg(format!("{label}像素布局无效")))
}

unsafe fn ffi_status<T>(
    result: std::thread::Result<Result<T, AppError>>,
    error: *mut *mut c_char,
    panic_message: &str,
    success: impl FnOnce(T) -> i32,
) -> i32 {
    match result {
        Ok(Ok(value)) => success(value),
        Ok(Err(core_error)) => {
            unsafe { write_error(error, error_message(&core_error)) };
            -1
        }
        Err(_) => {
            unsafe { write_error(error, panic_message) };
            -2
        }
    }
}

unsafe fn with_document_lock<T>(
    handle: *mut NativeDocument,
    body: impl FnOnce(&mut AnnotationService) -> Result<T, AppError>,
) -> Result<T, AppError> {
    let document = unsafe { document(handle) }?;
    let mut service = document
        .service
        .lock()
        .map_err(|_| AppError::Internal("文档锁已损坏".to_owned()))?;
    body(&mut service)
}

unsafe fn with_stitcher_lock<T>(
    handle: *mut NativeStitcher,
    body: impl FnOnce(&mut ScrollStitcher) -> Result<T, AppError>,
) -> Result<T, AppError> {
    // SAFETY: Every caller holds a live handle for the duration of the lock.
    unsafe {
        with_stitcher_slot(handle, |slot| {
            body(slot.as_mut().ok_or_else(finished_error)?)
        })
    }
}

fn finished_error() -> AppError {
    AppError::InvalidArg("长截图已结束".to_owned())
}

unsafe fn with_stitcher_slot<T>(
    handle: *mut NativeStitcher,
    body: impl FnOnce(&mut Option<ScrollStitcher>) -> Result<T, AppError>,
) -> Result<T, AppError> {
    // SAFETY: The caller supplies a live handle or a null pointer.
    let stitcher = unsafe { stitcher(handle) }?;
    let mut guard = stitcher
        .stitcher
        .lock()
        .map_err(|_| AppError::Internal("拼接器锁已损坏".to_owned()))?;
    body(&mut guard)
}

unsafe fn write_stitcher_output(
    handle: *mut NativeStitcher,
    output: *mut EtchNativeBuffer,
    error: *mut *mut c_char,
    panic_message: &str,
    produce: impl FnOnce(&mut Option<ScrollStitcher>) -> Result<RgbaImage, AppError>,
) -> i32 {
    if output.is_null() {
        unsafe { write_error(error, "输出指针为空") };
        return -1;
    }
    unsafe { *output = EtchNativeBuffer::empty() };
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        with_stitcher_slot(handle, produce)
    }));
    unsafe {
        ffi_status(result, error, panic_message, |image| {
            *output = EtchNativeBuffer::from_image(image);
            0
        })
    }
}

#[no_mangle]
pub extern "C" fn etch_core_version() -> *mut c_char {
    CString::new(env!("CARGO_PKG_VERSION"))
        .unwrap_or_else(|_| c"0.0.0".to_owned())
        .into_raw()
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_string_free(value: *mut c_char) {
    if !value.is_null() {
        // SAFETY: Caller transfers ownership of a string previously returned by this crate.
        drop(unsafe { CString::from_raw(value) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_document_create(
    width: u32,
    height: u32,
    error: *mut *mut c_char,
) -> *mut NativeDocument {
    if width == 0 || height == 0 {
        unsafe { write_error(error, "图像尺寸不能为零") };
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(NativeDocument {
        service: Mutex::new(AnnotationService::new(AnnotationDocument::new(
            width, height,
        ))),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_document_free(handle: *mut NativeDocument) {
    if !handle.is_null() {
        // SAFETY: Caller transfers exclusive ownership of a handle from `etch_core_document_create`.
        drop(unsafe { Box::from_raw(handle) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_document_json(
    handle: *mut NativeDocument,
    error: *mut *mut c_char,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        with_document_lock(handle, |service| {
            serde_json::to_string(&service.document)
                .map_err(|error| AppError::Internal(error.to_string()))
        })
    }));
    match result {
        Ok(Ok(json)) => CString::new(json)
            .unwrap_or_else(|_| c"{}".to_owned())
            .into_raw(),
        Ok(Err(core_error)) => {
            unsafe { write_error(error, error_message(&core_error)) };
            ptr::null_mut()
        }
        Err(_) => {
            unsafe { write_error(error, "Rust 文档序列化异常") };
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_document_add(
    handle: *mut NativeDocument,
    json: *const u8,
    length: usize,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let bytes = unsafe { input_json(json, length) }?;
        let annotation: Annotation = serde_json::from_slice(bytes)
            .map_err(|error| AppError::InvalidArg(error.to_string()))?;
        unsafe { with_document_lock(handle, |service| service.add(annotation).map(|_| ())) }
    }));
    unsafe { ffi_status(result, error, "Rust 文档操作异常", |()| 0) }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_document_update(
    handle: *mut NativeDocument,
    json: *const u8,
    length: usize,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let bytes = unsafe { input_json(json, length) }?;
        let annotation: Annotation = serde_json::from_slice(bytes)
            .map_err(|error| AppError::InvalidArg(error.to_string()))?;
        unsafe { with_document_lock(handle, |service| service.update(annotation)) }
    }));
    unsafe { ffi_status(result, error, "Rust 文档操作异常", |()| 0) }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_document_remove(
    handle: *mut NativeDocument,
    id: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let id = unsafe { parse_uuid_arg(id, "标注") }?;
        unsafe { with_document_lock(handle, |service| service.remove(id)) }
    }));
    unsafe { ffi_status(result, error, "Rust 文档操作异常", |()| 0) }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_document_change_color(
    handle: *mut NativeDocument,
    red: u8,
    green: u8,
    blue: u8,
    alpha: u8,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        with_document_lock(handle, |service| {
            service.change_all_colors(Color {
                r: red,
                g: green,
                b: blue,
                a: alpha,
            });
            Ok(())
        })
    }));
    unsafe { ffi_status(result, error, "Rust 文档操作异常", |()| 0) }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_document_undo(
    handle: *mut NativeDocument,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        with_document_lock(handle, |service| Ok(service.undo()))
    }));
    unsafe { ffi_status(result, error, "Rust 文档操作异常", i32::from) }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_document_redo(
    handle: *mut NativeDocument,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        with_document_lock(handle, |service| Ok(service.redo()))
    }));
    unsafe { ffi_status(result, error, "Rust 文档操作异常", i32::from) }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_document_resequence_step(
    handle: *mut NativeDocument,
    id: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let id = unsafe { parse_uuid_arg(id, "步骤") }?;
        unsafe { with_document_lock(handle, |service| service.resequence_steps(id)) }
    }));
    unsafe { ffi_status(result, error, "Rust 文档操作异常", |()| 0) }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_create(
    width: u32,
    height: u32,
    rgba: *const u8,
    length: usize,
    error: *mut *mut c_char,
) -> *mut NativeStitcher {
    match unsafe { decode_rgba_frame(rgba, length, width, height, "首帧") } {
        Ok(image) => Box::into_raw(Box::new(NativeStitcher {
            stitcher: Mutex::new(Some(ScrollStitcher::new(image))),
        })),
        Err(core_error) => {
            unsafe { write_error(error, error_message(&core_error)) };
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_push(
    handle: *mut NativeStitcher,
    rgba: *const u8,
    length: usize,
    width: u32,
    height: u32,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let frame = unsafe { borrow_rgba_frame(rgba, length, width, height, "后续帧") }?;
        unsafe { with_stitcher_lock(handle, |value| Ok(value.match_frame(frame) as i32)) }
    }));
    unsafe { ffi_status(result, error, "Rust 拼接器异常", |value| value) }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_push_owned(
    handle: *mut NativeStitcher,
    rgba: *mut u8,
    length: usize,
    width: u32,
    height: u32,
    error: *mut *mut c_char,
) -> i32 {
    let _guard = CMallocGuard(rgba);
    if rgba.is_null() || length == 0 {
        unsafe { write_error(error, "后续帧缓冲为空") };
        return -1;
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        if width == 0 || height == 0 {
            return Err(AppError::InvalidArg("后续帧尺寸无效".to_owned()));
        }
        let frame = unsafe { borrow_rgba_frame(rgba, length, width, height, "后续帧") }?;
        unsafe {
            with_stitcher_lock(handle, |value| {
                Ok(i32::from(value.match_frame(frame) == FrameMatch::Appended))
            })
        }
    }));
    unsafe { ffi_status(result, error, "Rust 拼接器异常", |value| value) }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_resync(
    handle: *mut NativeStitcher,
    rgba: *const u8,
    length: usize,
    width: u32,
    height: u32,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let frame = unsafe { decode_rgba_frame(rgba, length, width, height, "重同步帧") }?;
        unsafe { with_stitcher_lock(handle, |value| Ok(i32::from(value.resync(frame)))) }
    }));
    unsafe {
        ffi_status(result, error, "Rust 拼接器重同步异常", |value| {
            value
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_append_with_delta(
    handle: *mut NativeStitcher,
    rgba: *const u8,
    length: usize,
    width: u32,
    height: u32,
    delta: i32,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let frame = unsafe { decode_rgba_frame(rgba, length, width, height, "强制追加帧") }?;
        unsafe {
            with_stitcher_lock(handle, |value| {
                Ok(i32::from(value.append_signed(frame, delta)))
            })
        }
    }));
    unsafe {
        ffi_status(result, error, "Rust 拼接器强制追加异常", |value| {
            value
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_finish(
    handle: *mut NativeStitcher,
    output: *mut EtchNativeBuffer,
    error: *mut *mut c_char,
) -> i32 {
    unsafe {
        write_stitcher_output(handle, output, error, "Rust 拼接器异常", |guard| {
            guard.take().ok_or_else(finished_error)?.finish()
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_preview(
    handle: *mut NativeStitcher,
    max_width: u32,
    max_height: u32,
    output: *mut EtchNativeBuffer,
    error: *mut *mut c_char,
) -> i32 {
    unsafe {
        write_stitcher_output(handle, output, error, "Rust 预览渲染异常", |guard| {
            guard
                .as_ref()
                .ok_or_else(finished_error)?
                .preview(max_width, max_height)
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_set_expected_delta(
    handle: *mut NativeStitcher,
    signed_delta: i32,
    error: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        with_stitcher_lock(handle, |guard| {
            guard.set_expected_delta(signed_delta);
            Ok(())
        })
    }));
    unsafe { ffi_status(result, error, "Rust 拼接器异常", |()| 0) }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_resync_count(handle: *mut NativeStitcher) -> u32 {
    catch_unwind(AssertUnwindSafe(|| unsafe {
        with_stitcher_lock(handle, |value| {
            Ok(value.resynchronizations().min(u32::MAX as usize) as u32)
        })
    }))
    .ok()
    .and_then(Result::ok)
    .unwrap_or(0)
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_matched_frame_count(
    handle: *mut NativeStitcher,
) -> u32 {
    catch_unwind(AssertUnwindSafe(|| unsafe {
        with_stitcher_lock(handle, |value| {
            Ok(value.matched_frames().min(u32::MAX as usize) as u32)
        })
    }))
    .ok()
    .and_then(Result::ok)
    .unwrap_or(0)
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_output_height(handle: *mut NativeStitcher) -> u32 {
    catch_unwind(AssertUnwindSafe(|| unsafe {
        with_stitcher_lock(handle, |value| Ok(value.output_height()))
    }))
    .ok()
    .and_then(Result::ok)
    .unwrap_or(0)
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_extending_up(handle: *mut NativeStitcher) -> i32 {
    catch_unwind(AssertUnwindSafe(|| unsafe {
        with_stitcher_lock(handle, |value| Ok(i32::from(value.extending_up())))
    }))
    .ok()
    .and_then(Result::ok)
    .unwrap_or(0)
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_reached_output_limit(
    handle: *mut NativeStitcher,
) -> i32 {
    let reached = catch_unwind(AssertUnwindSafe(|| unsafe {
        with_stitcher_lock(handle, |value| Ok(value.reached_output_limit()))
    }));
    i32::from(matches!(reached, Ok(Ok(true))))
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_last_match(
    handle: *mut NativeStitcher,
    delta: *mut u32,
    score: *mut f32,
) -> i32 {
    if delta.is_null() || score.is_null() {
        return -1;
    }
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        with_stitcher_lock(handle, |value| {
            value
                .last_match()
                .ok_or_else(|| AppError::InvalidArg("最后一帧没有匹配结果".to_owned()))
        })
    }));
    match result {
        Ok(Ok((matched_delta, matched_score))) => {
            unsafe {
                *delta = matched_delta;
                *score = matched_score;
            }
            0
        }
        Ok(Err(_)) | Err(_) => -1,
    }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_stitcher_free(handle: *mut NativeStitcher) {
    if !handle.is_null() {
        // SAFETY: Caller transfers exclusive ownership of a handle from `etch_core_stitcher_create`.
        drop(unsafe { Box::from_raw(handle) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_buffer_free(buffer: *mut EtchNativeBuffer) {
    if buffer.is_null() {
        return;
    }
    // SAFETY: Caller guarantees non-null `buffer` is valid and exclusively accessible.
    let value = unsafe { &mut *buffer };
    if !value.data.is_null() && value.length > 0 {
        // SAFETY: `value.data` and `value.length` originated from `EtchNativeBuffer::from_image`
        // via `into_boxed_slice()` where length == capacity.
        drop(unsafe { Vec::from_raw_parts(value.data, value.length, value.length) });
    }
    *value = EtchNativeBuffer::empty();
}

#[no_mangle]
pub unsafe extern "C" fn etch_core_debug_document(handle: *mut NativeDocument) -> u32 {
    unsafe { document(handle) }
        .ok()
        .and_then(|document| {
            document
                .service
                .lock()
                .ok()
                .map(|value| value.document.revision as u32)
        })
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    extern "C" {
        fn malloc(size: usize) -> *mut c_void;
    }

    #[test]
    fn document_errors_keep_validation_precedence_and_status() {
        let mut error = ptr::null_mut();
        unsafe {
            let status = etch_core_document_add(ptr::null_mut(), ptr::null(), 0, &mut error);
            assert_eq!(status, -1);
            assert!(!error.is_null());
            assert_eq!(
                CStr::from_ptr(error).to_str().unwrap(),
                "参数无效：JSON 输入为空"
            );
            etch_core_string_free(error);

            error = ptr::null_mut();
            let status = etch_core_document_undo(ptr::null_mut(), &mut error);
            assert_eq!(status, -1);
            assert!(!error.is_null());
            assert_eq!(
                CStr::from_ptr(error).to_str().unwrap(),
                "参数无效：文档句柄为空"
            );
            etch_core_string_free(error);
        }
    }

    #[test]
    fn clipboard_png_is_lossless_and_rejects_invalid_or_translucent_input() {
        let mut output = EtchNativeBuffer::empty();
        let mut pixels = [17, 128, 211, 255, 0, 1, 2, 255];
        unsafe {
            assert!(etch_core_clipboard_png(
                pixels.as_ptr(),
                8,
                2,
                1,
                &mut output
            ));
            let bytes = slice::from_raw_parts(output.data, output.length);
            let image = image::load_from_memory(bytes).unwrap().to_rgba8();
            assert_eq!(image.dimensions(), (2, 1));
            assert_eq!(image.as_raw(), &pixels);
            etch_core_buffer_free(&mut output);

            for (width, height, len) in [(0, 1, 0), (2, 1, 7), (u32::MAX, u32::MAX, 8)] {
                assert!(!etch_core_clipboard_png(
                    pixels.as_ptr(),
                    len,
                    width,
                    height,
                    &mut output
                ));
            }
            assert!(!etch_core_clipboard_png(ptr::null(), 8, 2, 1, &mut output));
            assert!(!etch_core_clipboard_png(
                pixels.as_ptr(),
                8,
                2,
                1,
                ptr::null_mut()
            ));
            for offset in [3, 7] {
                pixels[offset] = 254;
                assert!(!etch_core_clipboard_png(
                    pixels.as_ptr(),
                    8,
                    2,
                    1,
                    &mut output
                ));
                assert!(output.data.is_null());
                pixels[offset] = 255;
            }
        }
    }

    #[test]
    fn stitcher_does_not_keep_borrowed_pixels_after_push() {
        let page = RgbaImage::from_fn(192, 290, |x, y| {
            let n = y.wrapping_mul(0x9e37_79b9) ^ x.wrapping_mul(0x85eb_ca77);
            image::Rgba([n as u8, (n >> 16) as u8, (n >> 24) as u8, 255])
        });
        let length = 192 * 240 * 4;
        let mut next = page.as_raw()[192 * 50 * 4..].to_vec();
        let mut output = EtchNativeBuffer::empty();
        let mut error = ptr::null_mut();
        unsafe {
            let handle = etch_core_stitcher_create(192, 240, page.as_ptr(), length, &mut error);
            assert!(!handle.is_null());
            for _ in 0..2 {
                let status =
                    etch_core_stitcher_push(handle, next.as_ptr(), length, 192, 240, &mut error);
                assert_eq!(status, FrameMatch::Pending as i32);
            }
            next.fill(0);
            assert_eq!(
                etch_core_stitcher_finish(handle, &mut output, &mut error),
                0
            );
            assert_eq!(
                slice::from_raw_parts(output.data, output.length),
                page.as_raw()
            );
            etch_core_buffer_free(&mut output);
            etch_core_stitcher_free(handle);
        }
    }

    #[test]
    fn push_owned_safely_frees_c_malloc_buffer_even_on_error() {
        let mut error = ptr::null_mut();
        unsafe {
            let len = 16;
            let raw = malloc(len).cast::<u8>();
            assert!(!raw.is_null());
            ptr::write_bytes(raw, 0xAB, len);
            // Invalid dimensions (width=0) should fail cleanly and free `raw` via C `free`.
            let status = etch_core_stitcher_push_owned(ptr::null_mut(), raw, len, 0, 2, &mut error);
            assert_eq!(status, -1);
            assert!(!error.is_null());
            etch_core_string_free(error);
        }
    }

    #[test]
    fn stitcher_rejects_overflowing_dimensions() {
        let mut error = ptr::null_mut();
        let pixel = [0_u8; 4];
        unsafe {
            let handle =
                etch_core_stitcher_create(u32::MAX, u32::MAX, pixel.as_ptr(), 4, &mut error);
            assert!(handle.is_null());
            assert!(!error.is_null());
            etch_core_string_free(error);
        }
    }
}
