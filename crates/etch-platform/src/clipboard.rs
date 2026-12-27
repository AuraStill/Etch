//! Windows needs a bitmap. On X11 a living selection owner must serve image/png.
use anyhow::{Context, Result};
use arboard::{Clipboard, ImageData};
use image::RgbaImage;
use std::{borrow::Cow, sync::Mutex};

static BOARD: Mutex<Option<Clipboard>> = Mutex::new(None);

fn with_clipboard<T>(f: impl FnOnce(&mut Clipboard) -> Result<T>) -> Result<T> {
    let mut owner = BOARD
        .lock()
        .map_err(|_| anyhow::anyhow!("剪贴板服务不可用"))?;
    if let Some(board) = owner.as_mut() {
        return f(board);
    }
    let clipboard = Clipboard::new().context("无法访问系统剪贴板，请使用 PNG 文件")?;
    f(owner.insert(clipboard))
}

pub fn copy_image(image: &RgbaImage) -> Result<()> {
    with_clipboard(|board| {
        board
            .set_image(ImageData {
                width: image.width() as usize,
                height: image.height() as usize,
                bytes: Cow::Borrowed(image.as_raw()),
            })
            .context("系统剪贴板写入失败，请尝试保存 PNG")
    })
}

pub fn read_image() -> Result<RgbaImage> {
    let data = with_clipboard(|board| board.get_image().context("剪贴板里没有可读取的图片"))?;
    let (w, h) = (u32::try_from(data.width)?, u32::try_from(data.height)?);
    super::check_size(w, h)?;
    RgbaImage::from_raw(w, h, data.bytes.into_owned()).context("剪贴板图片无效")
}
