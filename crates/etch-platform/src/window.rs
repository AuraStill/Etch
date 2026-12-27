//! Borrow only live application windows. Never retain a native handle across capture.
use raw_window_handle::{HasWindowHandle, RawWindowHandle};

#[cfg(target_os = "windows")]
pub fn set_hidden(window: &impl HasWindowHandle, hide: bool) -> bool {
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        IsIconic, IsWindowVisible, SW_HIDE, SW_SHOWNA, ShowWindow,
    };
    let Ok(handle) = window.window_handle() else {
        return false;
    };
    let RawWindowHandle::Win32(win) = handle.as_raw() else {
        return false;
    };
    let hwnd = win.hwnd.get() as _;
    // SAFETY: the caller holds the GPUI window on its owner thread for this entire call.
    unsafe {
        if hide && (IsWindowVisible(hwnd) == 0 || IsIconic(hwnd) != 0) {
            return false;
        }
        ShowWindow(hwnd, if hide { SW_HIDE } else { SW_SHOWNA });
    }
    true
}

#[cfg(target_os = "linux")]
fn x_window(window: &impl HasWindowHandle) -> Option<u32> {
    match window.window_handle().ok()?.as_raw() {
        RawWindowHandle::Xcb(x) => Some(x.window.get()),
        RawWindowHandle::Xlib(x) => Some(x.window as u32),
        _ => None,
    }
}

#[cfg(target_os = "linux")]
pub fn mapped(window: &impl HasWindowHandle) -> Option<bool> {
    use x11rb::protocol::xproto::{ConnectionExt, MapState};
    let id = x_window(window)?;
    let (conn, _) = x11rb::connect(None).ok()?;
    Some(conn.get_window_attributes(id).ok()?.reply().ok()?.map_state == MapState::VIEWABLE)
}

// Override-redirect overlays are not activated by an EWMH window manager.
#[cfg(target_os = "linux")]
pub fn focus_overlay(window: &impl HasWindowHandle) {
    use x11rb::protocol::xproto::{ConnectionExt, InputFocus};
    let Some(id) = x_window(window) else { return };
    if let Ok((conn, _)) = x11rb::connect(None)
        && let Ok(cookie) = conn.set_input_focus(InputFocus::PARENT, id, x11rb::CURRENT_TIME)
    {
        let _ = cookie.check();
    }
}

#[cfg(target_os = "linux")]
pub fn x11_step(x: i32, y: i32, target: &mut u64, direction: i32) -> anyhow::Result<()> {
    use x11rb::{connection::Connection, protocol::xproto::*};
    let (conn, index) = x11rb::connect(None)?;
    let root = conn.setup().roots[index].root;
    let (x, y) = (i16::try_from(x)?, i16::try_from(y)?);
    let pid_key = conn.intern_atom(true, b"_NET_WM_PID")?.reply()?.atom;
    anyhow::ensure!(pid_key != 0, "无法确认目标进程");
    let mut owner = None;
    let mut window = root;
    for _ in 0..16 {
        let reply = conn.translate_coordinates(root, window, x, y)?.reply()?;
        if reply.child == 0 {
            break;
        }
        window = reply.child;
        let property = conn
            .get_property(false, window, pid_key, AtomEnum::CARDINAL, 0, 1)?
            .reply()?;
        if let Some(pid) = property.value32().and_then(|mut v| v.next()) {
            owner = Some(pid);
        }
    }
    let pid = owner.unwrap_or(0);
    let token = (u64::from(pid) << 32) | u64::from(window);
    anyhow::ensure!(
        window != root
            && pid != 0
            && pid != std::process::id()
            && (*target == 0 || *target == token),
        "目标已变更"
    );
    *target = token;
    let p = conn.translate_coordinates(root, window, x, y)?.reply()?;
    for (response_type, mask) in [
        (BUTTON_PRESS_EVENT, EventMask::BUTTON_PRESS),
        (BUTTON_RELEASE_EVENT, EventMask::BUTTON_RELEASE),
    ] {
        let event = ButtonPressEvent {
            response_type,
            detail: if direction > 0 { 5 } else { 4 },
            sequence: 0,
            time: x11rb::CURRENT_TIME,
            root,
            event: window,
            child: 0,
            root_x: x,
            root_y: y,
            event_x: p.dst_x,
            event_y: p.dst_y,
            state: KeyButMask::default(),
            same_screen: true,
        };
        conn.send_event(true, window, mask, event)?.check()?;
    }
    Ok(())
}

#[cfg(target_os = "windows")]
pub fn exclude_hud(window: &impl HasWindowHandle) -> bool {
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        SetWindowDisplayAffinity, WDA_EXCLUDEFROMCAPTURE,
    };
    let Ok(handle) = window.window_handle() else {
        return false;
    };
    let RawWindowHandle::Win32(win) = handle.as_raw() else {
        return false;
    };
    // SAFETY: Only our own live HUD window is touched on its UI thread.
    unsafe { SetWindowDisplayAffinity(win.hwnd.get() as _, WDA_EXCLUDEFROMCAPTURE) != 0 }
}
