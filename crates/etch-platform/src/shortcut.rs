//! One event sink per application. A full channel coalesces repeat presses.
use async_channel::Sender;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Event {
    Capture,
    Delay,
    Show,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Preset {
    OptionSpace,
    ControlShift5,
    ControlShift6,
}
/// Session policy is separate from native handles so non-host desktop
/// configurations can exercise the same fallback paths under test.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Desktop {
    Mac,
    Windows,
    X11,
    Wayland,
}
impl Desktop {
    pub fn current() -> Self {
        if cfg!(target_os = "macos") {
            Self::Mac
        } else if cfg!(target_os = "windows") {
            Self::Windows
        } else if is_wayland() {
            Self::Wayland
        } else {
            Self::X11
        }
    }
    pub fn fullscreen(self) -> bool {
        matches!(self, Self::Windows | Self::Wayland)
    }
    pub fn can_request_scroll(self) -> bool {
        self != Self::Wayland
    }
    pub fn preset(self, alternate: bool) -> Option<Preset> {
        match (self, alternate) {
            (Self::Wayland, _) => None,
            (Self::Mac, false) => Some(Preset::OptionSpace),
            (Self::Mac, true) | (_, false) => Some(Preset::ControlShift5),
            (_, true) => Some(Preset::ControlShift6),
        }
    }
}
impl Preset {
    pub fn for_platform(alternate: bool) -> Self {
        Desktop::current()
            .preset(alternate)
            .unwrap_or(Self::ControlShift5)
    }
    pub fn label(self) -> &'static str {
        match self {
            Self::OptionSpace => "⌥ 空格",
            Self::ControlShift5 => "Ctrl ⇧ 5",
            Self::ControlShift6 => "Ctrl ⇧ 6",
        }
    }
}

pub fn is_wayland() -> bool {
    cfg!(target_os = "linux")
        && (std::env::var_os("WAYLAND_DISPLAY").is_some()
            || std::env::var("XDG_SESSION_TYPE").as_deref() == Ok("wayland"))
}

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
pub use linux::{Registration, portal};

#[cfg(target_os = "macos")]
mod native {
    use super::{Event, Preset, Sender};
    use std::{ffi::c_void, ptr::NonNull, sync::OnceLock};

    unsafe extern "C" {
        fn etch_hotkey_bind(alternate: bool, callback: extern "C" fn()) -> *mut c_void;
        fn etch_hotkey_release(token: *mut c_void);
    }

    static SENDER: OnceLock<Sender<Event>> = OnceLock::new();
    pub fn listen(tx: Sender<Event>) {
        let _ = SENDER.set(tx);
    }
    extern "C" fn capture() {
        if let Some(tx) = SENDER.get() {
            let _ = tx.try_send(Event::Capture);
        }
    }

    // NonNull keeps this process-local Carbon handle on the GPUI thread.
    pub struct Registration(NonNull<c_void>);
    impl Registration {
        pub fn bind(
            _tx: Sender<Event>,
            alternate: bool,
            _previous: Option<&Self>,
        ) -> anyhow::Result<(Self, &'static str)> {
            // SAFETY: main thread, static callback, unique token on success.
            let token = NonNull::new(unsafe { etch_hotkey_bind(alternate, capture) })
                .ok_or_else(|| anyhow::anyhow!("无法注册全局快捷键"))?;
            Ok((Self(token), Preset::for_platform(alternate).label()))
        }
    }
    impl Drop for Registration {
        fn drop(&mut self) {
            // SAFETY: this !Send owner releases its own token exactly once.
            unsafe { etch_hotkey_release(self.0.as_ptr()) };
        }
    }
}

#[cfg(target_os = "windows")]
mod native {
    use super::{Event, Preset, Sender};
    use global_hotkey::{
        GlobalHotKeyEvent, GlobalHotKeyManager, HotKeyState,
        hotkey::{Code, HotKey, Modifiers},
    };
    use std::sync::atomic::{AtomicU32, Ordering};

    static ACTIVE: AtomicU32 = AtomicU32::new(0);
    pub struct Registration {
        manager: std::rc::Rc<GlobalHotKeyManager>,
        key: HotKey,
    }
    impl Registration {
        pub fn bind(
            _tx: Sender<Event>,
            alternate: bool,
            previous: Option<&Self>,
        ) -> anyhow::Result<(Self, &'static str)> {
            let manager = if let Some(old) = previous {
                old.manager.clone()
            } else {
                std::rc::Rc::new(GlobalHotKeyManager::new()?)
            };
            let preset = Preset::for_platform(alternate);
            let ctrl_shift = Modifiers::CONTROL | Modifiers::SHIFT;
            let (mods, code) = match preset {
                Preset::OptionSpace => (Modifiers::ALT, Code::Space),
                Preset::ControlShift5 => (ctrl_shift, Code::Digit5),
                Preset::ControlShift6 => (ctrl_shift, Code::Digit6),
            };
            let key = HotKey::new(Some(mods), code);
            manager.register(key)?;
            ACTIVE.store(key.id(), Ordering::Release);
            Ok((Self { manager, key }, preset.label()))
        }
    }
    impl Drop for Registration {
        fn drop(&mut self) {
            let _ = ACTIVE.compare_exchange(self.key.id(), 0, Ordering::AcqRel, Ordering::Acquire);
            let _ = self.manager.unregister(self.key);
        }
    }
    pub fn listen(tx: Sender<Event>) {
        GlobalHotKeyEvent::set_event_handler(Some(move |event: GlobalHotKeyEvent| {
            if event.state == HotKeyState::Pressed && event.id == ACTIVE.load(Ordering::Acquire) {
                let _ = tx.try_send(Event::Capture);
            }
        }));
    }
}

#[cfg(any(target_os = "macos", target_os = "windows"))]
pub use native::Registration;

pub fn initialize(tx: Sender<Event>) {
    #[cfg(target_os = "macos")]
    super::macos::install_menu(tx.clone());
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    native::listen(tx);
    #[cfg(target_os = "linux")]
    drop(tx);
}

// Store only an explicitly chosen preset. The desktop portal owns Wayland bindings.
fn preference_path() -> anyhow::Result<std::path::PathBuf> {
    use anyhow::Context;
    Ok(dirs::config_dir()
        .context("无法定位配置目录")?
        .join("com.etch.screenshot.preview")
        .join("capture-key-v1"))
}

fn read_preference(path: &std::path::Path) -> bool {
    use std::io::Read;
    let mut buf = [0; 2];
    std::fs::File::open(path)
        .and_then(|mut f| f.read(&mut buf))
        .is_ok_and(|n| n == 1 && buf[0] == b'1')
}

pub fn alternate_preferred() -> bool {
    preference_path().is_ok_and(|p| read_preference(&p))
}

pub fn save_preference(alternate: bool) -> anyhow::Result<()> {
    write_preference(&preference_path()?, alternate)
}

fn write_preference(path: &std::path::Path, alternate: bool) -> anyhow::Result<()> {
    use std::io::Write;
    let dir = path
        .parent()
        .ok_or_else(|| anyhow::anyhow!("无法定位配置目录"))?;
    std::fs::create_dir_all(dir)?;
    let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
    tmp.write_all(if alternate { b"1" } else { b"0" })?;
    tmp.persist(path)?;
    Ok(())
}

#[cfg(not(target_os = "macos"))]
pub struct Tray {
    _handle: tray_icon::TrayIcon,
}

#[cfg(not(target_os = "macos"))]
pub fn tray(tx: Sender<Event>) -> anyhow::Result<Tray> {
    use tray_icon::{
        Icon, TrayIconBuilder,
        menu::{Menu, MenuEvent, MenuItem},
    };
    let menu = Menu::new();
    let capture = MenuItem::new("框选截图", true, None);
    let delay = MenuItem::new("延迟 3 秒截图", true, None);
    let show = MenuItem::new("显示 Etch", true, None);
    menu.append_items(&[&capture, &delay, &show])?;
    let ids = [capture.id().clone(), delay.id().clone(), show.id().clone()];
    MenuEvent::set_event_handler(Some(move |event: MenuEvent| {
        if let Some(i) = ids.iter().position(|id| *id == event.id) {
            let _ = tx.try_send([Event::Capture, Event::Delay, Event::Show][i]);
        }
    }));
    // A scale-independent viewfinder silhouette in the workspace accent.
    let mut pixels = vec![0u8; 32 * 32 * 4];
    for y in 0usize..32 {
        for x in 0usize..32 {
            let (a, b) = (x.min(31 - x), y.min(31 - y));
            let i = (y * 32 + x) * 4;
            let d = (x as f32 - 15.5).hypot(y as f32 - 15.5);
            if (2..=5).contains(&a.min(b)) && a.max(b) < 12 || d < 5. {
                pixels[i..i + 4].copy_from_slice(&[73, 221, 165, 255]);
            }
        }
    }
    let icon = Icon::from_rgba(pixels, 32, 32)?;
    let handle = TrayIconBuilder::new()
        .with_tooltip("Etch 截图")
        .with_menu(Box::new(menu))
        .with_icon(icon)
        .build()?;
    Ok(Tray { _handle: handle })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn saved_key_survives_restart_and_ignores_invalid_preferences() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("prefs").join("key");
        assert!(!read_preference(&path));
        write_preference(&path, true).unwrap();
        assert!(read_preference(&path));
        write_preference(&path, false).unwrap();
        assert!(!read_preference(&path));
        std::fs::write(&path, b"12").unwrap();
        assert!(!read_preference(&path));
    }
}
