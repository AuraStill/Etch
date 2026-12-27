use anyhow::{Context, Result, ensure};
use etch_engine::{CaptureSource, check_size};
use image::RgbaImage;

/// The identity is stable for the lifetime of this capture, not an array index.
/// Linux compositor output identifiers belong to a separate connection from GPUI.
pub struct Display {
    pub id: u32,
    pub number: usize,
    pub count: usize,
    #[cfg(not(target_os = "macos"))]
    pub bounds: (i32, i32, u32, u32),
}

pub struct Screen {
    pub display: Display,
    #[cfg(not(target_os = "macos"))]
    monitor: xcap::Monitor,
}

fn choose(ids: &[u32], pointer: Option<u32>, previous: Option<u32>) -> Result<usize> {
    ensure!(!ids.is_empty(), "没有可用的屏幕，请检查桌面会话或打开图片");
    let position = |id| ids.iter().position(|&n| n == id);
    if let Some(id) = previous {
        return Ok((position(id).context("显示器已变更，请重新截图")? + 1) % ids.len());
    }
    Ok(pointer.and_then(position).unwrap_or(0))
}

pub fn needs_hide() -> bool {
    #[cfg(target_os = "macos")]
    {
        !super::macos::excludes_own_windows()
    }
    #[cfg(not(target_os = "macos"))]
    {
        true
    }
}

#[cfg(target_os = "macos")]
pub fn resolve(previous: Option<u32>) -> Result<Screen> {
    let (ids, pointer) = super::macos::displays()?;
    let index = choose(&ids, Some(pointer), previous)?;
    Ok(Screen {
        display: Display {
            id: ids[index],
            number: index + 1,
            count: ids.len(),
        },
    })
}

#[cfg(target_os = "windows")]
fn pointer_id(_monitors: &[xcap::Monitor]) -> Option<u32> {
    use windows_sys::Win32::{
        Foundation::POINT,
        Graphics::Gdi::{MONITOR_DEFAULTTONEAREST, MonitorFromPoint},
        UI::WindowsAndMessaging::GetCursorPos,
    };
    let mut p = POINT { x: 0, y: 0 };
    // SAFETY: the output pointer is initialized and owned by this function.
    unsafe {
        if GetCursorPos(&mut p) == 0 {
            return None;
        }
        let h = MonitorFromPoint(p, MONITOR_DEFAULTTONEAREST);
        (!h.is_null()).then_some(h as usize as u32)
    }
}

#[cfg(target_os = "linux")]
fn pointer_id(monitors: &[xcap::Monitor]) -> Option<u32> {
    use x11rb::{connection::Connection, protocol::xproto::ConnectionExt};
    if super::shortcut::is_wayland() {
        return None;
    }
    let (conn, i) = x11rb::connect(None).ok()?;
    let p = conn
        .query_pointer(conn.setup().roots[i].root)
        .ok()?
        .reply()
        .ok()?;
    monitors
        .iter()
        .find(|m| {
            let scale = m.scale_factor().unwrap_or(1.);
            let (x, y) = (p.root_x as f32 / scale, p.root_y as f32 / scale);
            let (Ok(l), Ok(t), Ok(w), Ok(h)) = (m.x(), m.y(), m.width(), m.height()) else {
                return false;
            };
            (l as f32..l as f32 + w as f32).contains(&x)
                && (t as f32..t as f32 + h as f32).contains(&y)
        })
        .and_then(|m| m.id().ok())
}

#[cfg(not(target_os = "macos"))]
pub fn resolve(previous: Option<u32>) -> Result<Screen> {
    let monitors = xcap::Monitor::all().context("无法列出屏幕，请检查桌面会话或打开图片")?;
    let ids = monitors
        .iter()
        .map(xcap::Monitor::id)
        .collect::<Result<Vec<_>, _>>()?;
    let pointer = pointer_id(&monitors).or_else(|| {
        monitors
            .iter()
            .find(|m| m.is_primary().unwrap_or(false))
            .and_then(|m| m.id().ok())
    });
    let i = choose(&ids, pointer, previous)?;
    let m = &monitors[i];
    Ok(Screen {
        display: Display {
            id: ids[i],
            number: i + 1,
            count: ids.len(),
            bounds: (m.x()?, m.y()?, m.width()?, m.height()?),
        },
        monitor: m.clone(),
    })
}

impl CaptureSource for Screen {
    fn excludes_own_windows(&self) -> bool {
        !needs_hide()
    }
    fn capture(&self) -> Result<RgbaImage> {
        #[cfg(target_os = "macos")]
        let pixels = super::macos::capture(self.display.id)?;
        #[cfg(not(target_os = "macos"))]
        let pixels = self
            .monitor
            .capture_image()
            .context("截图未完成，请检查授权或打开图片")?;
        check_size(pixels.width(), pixels.height())?;
        Ok(pixels)
    }
}

#[cfg(test)]
mod tests {
    use super::choose;
    #[test]
    fn follows_pointer_rotates_by_id_and_handles_hot_unplug() {
        assert_eq!(choose(&[900, 7, 120], Some(7), None).unwrap(), 1);
        assert_eq!(choose(&[7, 120, 900], Some(7), Some(120)).unwrap(), 2);
        assert_eq!(choose(&[900, 7, 120], None, Some(120)).unwrap(), 0);
        assert!(choose(&[7, 120], None, Some(900)).is_err());
        assert!(choose(&[], None, None).is_err());
    }
}
