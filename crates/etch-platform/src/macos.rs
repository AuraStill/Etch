use anyhow::{Result, ensure};
use image::RgbaImage;
use std::ffi::c_char;

/// Matches native/NativeSupport/include/EtchNativeSupport.h.
#[repr(C)]
#[derive(Default)]
struct Capture {
    pixels: *mut u8,
    length: usize,
    width: u32,
    height: u32,
    error: *mut c_char,
}
#[repr(C)]
struct OwnedBytes {
    data: *mut u8,
    length: usize,
    capacity: usize,
}
impl From<Vec<u8>> for OwnedBytes {
    fn from(bytes: Vec<u8>) -> Self {
        let (data, length, capacity) = bytes.into_raw_parts();
        Self {
            data,
            length,
            capacity,
        }
    }
}
extern "C" fn release_bytes(bytes: OwnedBytes) {
    // SAFETY: each non-cloned allocation was transferred to exactly one NSData,
    // whose deallocator calls back once with the unchanged Rust allocation.
    unsafe {
        drop(Vec::from_raw_parts(
            bytes.data,
            bytes.length,
            bytes.capacity,
        ))
    }
}

unsafe extern "C" {
    fn etch_configure_floating(view: *mut std::ffi::c_void, compact: bool);
    fn etch_publish_image(
        png: OwnedBytes,
        tiff: OwnedBytes,
        release: extern "C" fn(OwnedBytes),
        isolated: bool,
    ) -> bool;
    fn etch_filters_own_windows() -> bool;
    fn etch_capture_display(display: u32, result: *mut Capture) -> i32;
    fn etch_active_screens(ids: *mut u32, capacity: u32, pointer: *mut u32) -> u32;
    fn etch_configure_overlay(view: *mut std::ffi::c_void, display: u32) -> bool;
    fn etch_preview_menu(callback: extern "C" fn(i32));
    fn etch_focus_owner() -> i32;
    fn etch_focus_restore(pid: i32);
    fn etch_capture_result_free(result: *mut Capture);
}

pub fn configure_pin(window: &impl raw_window_handle::HasWindowHandle) {
    configure_floating(window, false);
}

pub fn configure_scroll_panel(window: &impl raw_window_handle::HasWindowHandle) {
    configure_floating(window, true);
}

fn configure_floating(window: &impl raw_window_handle::HasWindowHandle, compact: bool) {
    if let Ok(handle) = window.window_handle()
        && let raw_window_handle::RawWindowHandle::AppKit(view) = handle.as_raw()
    {
        // SAFETY: the borrowed AppKit handle keeps this NSView alive for the call.
        // Cocoa access is restricted to the main thread by the bridge.
        unsafe { etch_configure_floating(view.ns_view.as_ptr(), compact) }
    }
}

fn clipboard_formats(image: &RgbaImage) -> Result<(Vec<u8>, Vec<u8>)> {
    use image::{ExtendedColorType, ImageEncoder, codecs::tiff::TiffEncoder};
    let mut png = Vec::new();
    super::write_png(image, &mut png)?;
    let mut tiff = std::io::Cursor::new(Vec::with_capacity(image.as_raw().len() + 1024));
    TiffEncoder::new(&mut tiff).write_image(
        image.as_raw(),
        image.width(),
        image.height(),
        ExtendedColorType::Rgba8,
    )?;
    Ok((png, tiff.into_inner()))
}

pub fn copy_image(image: &RgbaImage) -> Result<()> {
    publish(image, false)
}

fn publish(image: &RgbaImage, isolated: bool) -> Result<()> {
    let (png, tiff) = clipboard_formats(image)?;
    // SAFETY: NSData takes both allocations and releases them via release_bytes.
    ensure!(
        unsafe { etch_publish_image(png.into(), tiff.into(), release_bytes, isolated) },
        "系统剪贴板写入失败，请尝试保存 PNG"
    );
    Ok(())
}

#[test]
fn clipboard_formats_roundtrip_without_accessing_system_clipboard() {
    let original = RgbaImage::from_fn(48, 128, |x, y| {
        image::Rgba([x as u8, 175, 120, (y * 2) as u8])
    });
    let (png, tiff) = clipboard_formats(&original).unwrap();
    for data in [png, tiff] {
        assert_eq!(super::image_from_bytes(&data).unwrap(), original);
    }
}

#[test]
#[ignore = "requires macOS pasteboard service, uses only a unique private pasteboard"]
fn annotated_selection_round_trips_on_private_pasteboard() {
    use etch_engine::{Color, Editor, Point, Region, Tool};
    let image = RgbaImage::from_fn(1920, 1080, |x, y| image::Rgba([x as u8, y as u8, 55, 255]));
    let mut editor = Editor::new(image).unwrap();
    for tool in [Tool::Arrow, Tool::Mosaic] {
        let x = if tool == Tool::Arrow { 100. } else { 650. };
        editor
            .commit(
                tool,
                vec![
                    Point { x, y: 80. },
                    Point {
                        x: x + 240.,
                        y: 385.,
                    },
                ],
                Color {
                    r: 255,
                    g: 0,
                    b: 0,
                    a: 255,
                },
                5.,
            )
            .unwrap();
    }
    for (i, tool) in [Tool::Text, Tool::Note, Tool::Step].into_iter().enumerate() {
        editor
            .set_label(
                None,
                etch_engine::LabelSpec {
                    tool,
                    anchor: Point {
                        x: 90. + 280. * i as f32,
                        y: 290.,
                    },
                    tip: Some(Point { x: 320., y: 180. }),
                    text: if tool == Tool::Step {
                        String::new()
                    } else {
                        "本地验证 Etch".into()
                    },
                    size: 24,
                    color: Color {
                        r: 16,
                        g: 180,
                        b: 99,
                        a: 255,
                    },
                },
                editor.scene().full(),
            )
            .unwrap();
    }
    let area = Region {
        x: 64,
        y: 32,
        w: 1024,
        h: 472,
    };
    let output = editor.scene().output(area).unwrap();
    let (png, tiff) = clipboard_formats(&output).unwrap();
    for data in [png, tiff] {
        assert!(super::image_from_bytes(&data).unwrap() == *output);
    }
    publish(&output, true).unwrap();
}

pub(super) fn excludes_own_windows() -> bool {
    // SAFETY: this only reads the OS version and has no arguments or side effects.
    unsafe { etch_filters_own_windows() }
}

impl Drop for Capture {
    fn drop(&mut self) {
        // SAFETY: only the C bridge allocates these buffers. This type is never cloned.
        unsafe { etch_capture_result_free(self) }
    }
}

pub fn configure_overlay(window: &impl raw_window_handle::HasWindowHandle, display: u32) -> bool {
    if let Ok(handle) = window.window_handle()
        && let raw_window_handle::RawWindowHandle::AppKit(view) = handle.as_raw()
    {
        // SAFETY: synchronous main-thread call with a borrowed NSView.
        return unsafe { etch_configure_overlay(view.ns_view.as_ptr(), display) };
    }
    false
}

pub(super) fn install_menu(sender: async_channel::Sender<super::shortcut::Event>) {
    use super::shortcut::Event;
    static SENDER: std::sync::OnceLock<async_channel::Sender<Event>> = std::sync::OnceLock::new();
    extern "C" fn invoke(tag: i32) {
        let cmd = match tag {
            0 => Event::Capture,
            1 => Event::Delay,
            _ => Event::Show,
        };
        if let Some(tx) = SENDER.get() {
            let _ = tx.try_send(cmd);
        }
    }
    let _ = SENDER.set(sender);
    // SAFETY: application-lifetime function pointer, called on the Cocoa thread.
    unsafe { etch_preview_menu(invoke) }
}

pub fn focus_owner() -> i32 {
    // SAFETY: called by the main thread before changing activation.
    unsafe { etch_focus_owner() }
}
pub fn restore_focus(pid: i32) {
    // SAFETY: Cocoa validates the PID and foreground state on the main thread.
    unsafe { etch_focus_restore(pid) }
}

pub(super) fn displays() -> Result<(Vec<u32>, u32)> {
    let mut ids = [0u32; 64];
    let mut pointer = 0;
    // SAFETY: storage matches the capacity and both pointers live through the call.
    let count = unsafe { etch_active_screens(ids.as_mut_ptr(), ids.len() as u32, &mut pointer) };
    ensure!(count > 0 && count <= 64, "没有可用屏幕");
    Ok((ids[..count as usize].to_vec(), pointer))
}

pub(super) fn capture(display: u32) -> Result<RgbaImage> {
    let mut result = Capture::default();
    // SAFETY: synchronous call with a unique, initialized out-parameter, valid through return.
    let code = unsafe { etch_capture_display(display, &mut result) };
    unpack(result, code)
}
fn unpack(result: Capture, code: i32) -> Result<RgbaImage> {
    ensure!(code != -4, "屏幕已断开，请重新截图");
    ensure!(
        code != -3,
        "请在系统设置的「隐私与安全性」中允许当前应用录制屏幕，然后重启应用"
    );
    ensure!(code == 0, "系统采集失败，请检查屏幕录制权限或打开本地图片");
    let Capture {
        pixels,
        length,
        width,
        height,
        ..
    } = result;
    super::check_size(width, height)?;
    ensure!(
        !pixels.is_null() && length == width as usize * height as usize * 4,
        "采集像素不完整"
    );
    // SAFETY: C supplies length bytes until Capture::drop. Vec must not take ownership of malloc.
    let mut data = unsafe { std::slice::from_raw_parts(pixels, length) }.to_vec();
    // Core Graphics returns premultiplied channels. The Rust document uses straight RGBA.
    for pixel in data.as_chunks_mut::<4>().0 {
        let alpha = pixel[3] as u32;
        if (1..255).contains(&alpha) {
            for c in &mut pixel[..3] {
                *c = ((*c as u32 * 255 + alpha / 2) / alpha).min(255) as u8;
            }
        }
    }
    RgbaImage::from_raw(width, height, data).ok_or_else(|| anyhow::anyhow!("采集像素无效"))
}

#[test]
#[ignore = "requires Etch Test Scene on each display and existing macOS capture permission"]
fn authorized_desktop_to_private_board() {
    use etch_engine::{Editor, Region};
    use std::time::{Duration, Instant};
    let (screens, _) = displays().unwrap();
    for (index, &id) in screens.iter().enumerate() {
        for round in 1..=3 {
            verify_coverage(&screens);
            let start = Instant::now();
            let pixels = capture(id).unwrap();
            let capture_ms = start.elapsed().as_secs_f64() * 1000.;
            let dims = pixels.dimensions();
            let editor = Editor::new(pixels).unwrap();
            let crop = Region {
                x: 128,
                y: 180,
                w: 1024.min(dims.0 - 256),
                h: 640.min(dims.1 - 360),
            };
            let output = editor.scene().output(crop).unwrap();
            assert!(output.pixels().any(|p| p[0] < 80 && p[1] < 100));
            assert!(output.pixels().any(|p| p[0] > 240 && p[1] > 240));
            publish(&output, true).unwrap();
            verify_coverage(&screens);
            let start = Instant::now();
            let mut stream = Sampler::start(id, crop, dims).unwrap();
            let sample = loop {
                if let Some(pixels) = stream.next().unwrap() {
                    break pixels;
                }
                assert!(start.elapsed() < Duration::from_secs(4), "stream timed out");
                std::thread::sleep(Duration::from_millis(4));
            };
            let first_ms = start.elapsed().as_secs_f64() * 1000.;
            assert_eq!(sample.dimensions(), output.dimensions());
            let diff = sample
                .iter()
                .zip(output.iter())
                .map(|(a, b)| a.abs_diff(*b) as u64)
                .sum::<u64>() as f64
                / sample.len() as f64;
            assert!(
                diff < 4.,
                "frozen image and live stream do not align: {diff}"
            );
            let stop = Instant::now();
            drop(stream);
            println!(
                "display,{index},{round},{},{},{capture_ms:.2},{first_ms:.2},{:.2},{diff:.3}",
                dims.0,
                dims.1,
                stop.elapsed().as_secs_f64() * 1000.
            );
        }
    }
}

use std::{ffi::c_void, ptr::NonNull};
pub(crate) struct Sampler(NonNull<c_void>);
unsafe extern "C" {
    fn CGPreflightPostEventAccess() -> bool;
    fn CGPreflightScreenCaptureAccess() -> bool;
    fn etch_request_scroll_access();
    fn etch_sample_start(id: u32, r: *const u32) -> *mut c_void;
    fn etch_sample_take(s: *mut c_void, out: *mut Capture) -> i32;
    fn etch_sample_stop(s: *mut c_void);
    fn etch_sample_advance(s: *mut c_void, target: *mut u64, direction: i32) -> bool;
}
pub fn can_record_screen() -> bool {
    // SAFETY: permission check only, without reading a frame.
    unsafe { CGPreflightScreenCaptureAccess() }
}
pub fn can_scroll() -> bool {
    // SAFETY: check the exact permission used by the wheel event sender.
    unsafe { CGPreflightPostEventAccess() }
}
/// Call only for an explicit automatic scrolling or permission request.
pub fn request_scroll_access() {
    // SAFETY: enqueues a system request on the main queue without borrowed data.
    unsafe { etch_request_scroll_access() }
}
impl Sampler {
    pub(crate) fn start(id: u32, area: etch_engine::Region, (w, h): (u32, u32)) -> Result<Self> {
        let rect = [area.x, area.y, area.w, area.h, w, h];
        // SAFETY: native code synchronously copies the 6 scalars. Sampler stays
        // on a single worker and owns the returned sink until Drop.
        NonNull::new(unsafe { etch_sample_start(id, rect.as_ptr()) })
            .map(Self)
            .ok_or_else(|| anyhow::anyhow!("无法启动长截图，请检查显示器或屏幕录制权限"))
    }
    pub(crate) fn next(&mut self) -> Result<Option<RgbaImage>> {
        let mut frame = Capture::default();
        // SAFETY: atomically transfers one allocation, released by Capture::drop.
        let code = unsafe { etch_sample_take(self.0.as_ptr(), &mut frame) };
        if code == 1 {
            return Ok(None);
        }
        unpack(frame, code).map(Some)
    }
    pub(crate) fn advance(&mut self, target: &mut u64, direction: i32) -> bool {
        // SAFETY: both opaque handle and in/out token are valid for this call.
        unsafe { etch_sample_advance(self.0.as_ptr(), target, direction) }
    }
}
impl Drop for Sampler {
    fn drop(&mut self) {
        // SAFETY: stop drains the callback queue before freeing the unique sink.
        unsafe { etch_sample_stop(self.0.as_ptr()) }
    }
}

#[cfg(test)]
fn verify_coverage(screens: &[u32]) {
    unsafe extern "C" {
        fn etch_controlled_surface(display: u32) -> bool;
    }
    for &display in screens {
        // SAFETY: read-only metadata preflight, no permission prompt.
        assert!(
            unsafe { etch_controlled_surface(display) },
            "uncovered display or no permission"
        );
    }
}

#[test]
#[ignore = "requires Etch Test Scene and manual downward scrolling on the main display"]
fn controlled_manual_scroll() {
    use crate::scroll::{Action, Event, Source, start};
    use std::time::{Duration, Instant};
    let (screens, _) = displays().unwrap();
    verify_coverage(&screens);
    let id = screens[0];
    let pixels = capture(id).unwrap();
    let area = etch_engine::Region {
        x: 96,
        y: 180,
        w: 1160,
        h: 800,
    };
    assert!(area.fits(pixels.dimensions()));
    let src = Source {
        display: id,
        dimensions: pixels.dimensions(),
        area,
        practice: false,
    };
    let first = image::imageops::crop_imm(&pixels, area.x, area.y, area.w, area.h).to_image();
    drop(pixels);
    verify_coverage(&screens);
    let (control, events) = start(src, first).unwrap();
    let deadline = Instant::now() + Duration::from_secs(45);
    let mut heights = vec![];
    let mut finishing = false;
    while Instant::now() < deadline {
        verify_coverage(&screens);
        if let Ok(event) = events.try_recv() {
            match event {
                Event::Progress {
                    height,
                    paused,
                    hint,
                    ..
                } => {
                    assert!(!paused, "{hint}");
                    if heights.last() != Some(&height) {
                        heights.push(height);
                    }
                    if !finishing && height >= area.h + 400 {
                        control.try_send(Action::Finish).unwrap();
                        finishing = true;
                    }
                }
                Event::Done(image) => {
                    assert!(image.height() >= area.h + 400);
                    assert_eq!(image.width(), area.w);
                    assert!(image.height() >= *heights.last().unwrap());
                    println!(
                        "controlled manual scroll: heights={heights:?}, result={:?}",
                        image.dimensions()
                    );
                    return;
                }
                Event::Error(e) => panic!("{e}"),
            }
        }
        std::thread::sleep(Duration::from_millis(48));
    }
    panic!("expected downward scrolling on primary test page, heights={heights:?}");
}

#[test]
fn capture_rejection_and_hot_unplug_are_actionable_before_reading_pixels() {
    for (status, expected) in [(-3, "系统设置"), (-4, "屏幕已断开"), (-1, "本地图片")]
    {
        let err = unpack(Capture::default(), status).unwrap_err();
        assert!(err.to_string().contains(expected));
    }
    let invalid = Capture {
        width: 320,
        height: 240,
        ..Default::default()
    };
    assert!(
        unpack(invalid, 0)
            .unwrap_err()
            .to_string()
            .contains("像素不完整")
    );
}

#[test]
#[ignore = "requires a fresh Etch Test Scene on all screens, 2x main and permission to scroll"]
fn controlled_full_height() {
    use std::time::{Duration, Instant};
    let (screens, _) = displays().unwrap();
    assert!(can_scroll());
    let id = screens[0];
    let area = etch_engine::Region {
        x: 96,
        y: 180,
        w: 1160,
        h: 800,
    };
    let mut target = 0;
    // The fixture clamps motion at 3800 points. Each 86-point row starts
    // with a full-width colored stripe. Inspect only geometric information.
    let expected_height = area.h + 3800 * 2;
    let expected: Vec<_> = (164..expected_height).step_by(172).collect();
    for direction in [1, -1] {
        verify_coverage(&screens);
        let pixels = capture(id).unwrap();
        let dimensions = pixels.dimensions();
        assert_eq!(dimensions, (2560, 1600));
        let first = image::imageops::crop_imm(&pixels, area.x, area.y, area.w, area.h).to_image();
        drop(pixels);
        verify_coverage(&screens);
        let mut stream = Sampler::start(id, area, dimensions).unwrap();
        let mut stitch = etch_engine::ScrollStitcher::new(first);
        let mut steps = 0;
        let mut stagnant = 0;
        while steps < 90 && stagnant < 5 {
            verify_coverage(&screens);
            if steps > 0 {
                assert!(stream.advance(&mut target, direction));
            }
            steps += 1;
            let height = stitch.output_height();
            let now = Instant::now();
            while now.elapsed() < Duration::from_millis(170) {
                std::thread::sleep(Duration::from_millis(18));
                if let Some(frame) = stream.next().unwrap() {
                    stitch.push(frame);
                }
            }
            stagnant = if height == stitch.output_height() {
                stagnant + 1
            } else {
                0
            };
        }
        drop(stream);
        let out = stitch.finish().unwrap();
        let stripe = |y| out.get_pixel(30, y)[2] < 235;
        let bands: Vec<_> = (1..out.height())
            .filter(|&y| stripe(y) && !stripe(y - 1))
            .collect();
        println!(
            "direction={direction} events={} height={} stripes={}",
            steps - 1,
            out.height(),
            bands.len()
        );
        assert_eq!(out.height(), expected_height);
        assert_eq!(bands, expected);
    }
}
