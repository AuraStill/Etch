use anyhow::{Context, Result, ensure};
use etch_engine::{MAX_EDGE, check_size};
// Release identity never depends on the version, CPU or signing certificate.
#[cfg(feature = "distribution")]
pub const APP_ID: &str = "com.etch.screenshot";
#[cfg(not(feature = "distribution"))]
pub const APP_ID: &str = "com.etch.screenshot.preview";

pub mod ocr;
pub mod screen;
pub mod scroll;
pub mod shortcut;
pub mod storage;
#[cfg(not(target_os = "macos"))]
pub mod window;
use image::{ImageDecoder, ImageFormat, ImageReader, RgbaImage};
use std::{
    io::{BufWriter, Write},
    path::Path,
};

#[cfg(target_os = "macos")]
mod macos;
#[cfg(not(target_os = "macos"))]
pub use clipboard::copy_image;
#[cfg(target_os = "macos")]
pub use macos::{
    can_record_screen, can_scroll, configure_overlay, configure_pin, configure_scroll_panel,
    copy_image, focus_owner, request_scroll_access, restore_focus,
};
#[cfg(not(target_os = "macos"))]
pub mod clipboard;

#[cfg(target_os = "windows")]
pub fn focus_owner() -> isize {
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        GetForegroundWindow, GetWindowThreadProcessId,
    };
    let mut owner = 0;
    // SAFETY: only the opaque HWND value is stored. No pointer is dereferenced.
    unsafe {
        let hwnd = GetForegroundWindow();
        GetWindowThreadProcessId(hwnd, &mut owner);
        if owner == std::process::id() {
            0
        } else {
            hwnd as isize
        }
    }
}

#[cfg(target_os = "windows")]
pub fn restore_focus(previous: isize) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        GetForegroundWindow, GetWindowThreadProcessId, SetForegroundWindow,
    };
    let mut owner = 0;
    // SAFETY: Windows validates the handle. Do not steal focus after an app switch.
    unsafe {
        GetWindowThreadProcessId(GetForegroundWindow(), &mut owner);
        if owner == std::process::id() {
            SetForegroundWindow(previous as _);
        }
    }
}

pub fn open_image(path: &Path) -> Result<RgbaImage> {
    decode(ImageReader::open(path).context("图片无法打开")?)
}
pub fn image_from_bytes(data: &[u8]) -> Result<RgbaImage> {
    decode(ImageReader::new(std::io::Cursor::new(data)))
}
fn decode(reader: ImageReader<impl std::io::BufRead + std::io::Seek>) -> Result<RgbaImage> {
    let mut reader = reader.with_guessed_format()?;
    ensure!(
        matches!(
            reader.format(),
            Some(ImageFormat::Png | ImageFormat::Jpeg | ImageFormat::WebP | ImageFormat::Tiff)
        ),
        "请选择 PNG、JPEG、WebP 或 TIFF 图片"
    );
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(MAX_EDGE);
    limits.max_image_height = Some(MAX_EDGE);
    limits.max_alloc = Some(256 * 1024 * 1024);
    reader.limits(limits);
    let mut decoder = reader.into_decoder().context("无法读取图像信息")?;
    let (w, h) = decoder.dimensions();
    check_size(w, h)?;
    let orientation = decoder.orientation()?;
    let mut image = image::DynamicImage::from_decoder(decoder).context("图片数据无效")?;
    image.apply_orientation(orientation);
    Ok(image.into_rgba8())
}

pub fn write_png(image: &RgbaImage, output: impl Write) -> Result<()> {
    let mut encoder = png::Encoder::new(output, image.width(), image.height());
    encoder.set_color(png::ColorType::Rgba);
    encoder.set_depth(png::BitDepth::Eight);
    encoder.set_source_srgb(png::SrgbRenderingIntent::Perceptual);
    encoder.set_compression(png::Compression::Fast);
    encoder.set_filter(png::Filter::Paeth);
    let mut writer = encoder.write_header()?;
    writer.write_image_data(image.as_raw())?;
    writer.finish()?;
    Ok(())
}

pub fn save_png(image: &RgbaImage, path: &Path) -> Result<()> {
    ensure!(
        path.extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("png")),
        "请将文件名设为 .png"
    );
    let directory = path.parent().context("请选择保存目录")?;
    let mut temp = tempfile::NamedTempFile::new_in(directory).context("无法在此目录中保存")?;
    {
        let mut out = BufWriter::new(temp.as_file_mut());
        write_png(image, &mut out)?;
        out.flush()?;
    }
    temp.as_file().sync_all()?;
    temp.persist_noclobber(path)
        .map_err(|e| e.error)
        .context("保存失败，请选择未使用的文件名和可写目录")?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn round_trip_and_no_overwrite() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("test.png");
        let image = RgbaImage::from_fn(21, 11, |x, y| image::Rgba([x as u8, 45, 97, y as u8]));
        save_png(&image, &file).unwrap();
        assert!(save_png(&RgbaImage::new(1, 1), &file).is_err());
        assert_eq!(image, open_image(&file).unwrap());
        assert_eq!(dir.path().read_dir().unwrap().count(), 1);
    }
    #[test]
    fn enforce_limits_before_decode() {
        assert!(check_size(0, 1).is_err());
        assert!(check_size(1024, 32768).is_ok());
        assert!(check_size(1025, 32768).is_err());
        assert!(check_size(u32::MAX, u32::MAX).is_err());
    }
}
