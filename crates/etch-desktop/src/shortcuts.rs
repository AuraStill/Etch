use super::*;
use etch_platform::shortcut::{self, Event, Preset, Registration};

pub(super) struct Shortcuts {
    tx: async_channel::Sender<Event>,
    binding: Option<Registration>,
    alternate: bool,
    pub label: String,
    _listener: Task<()>,
    #[cfg(not(target_os = "macos"))]
    _tray: Option<shortcut::Tray>,
    #[cfg(target_os = "linux")]
    portal: Option<Task<()>>,
}

impl Global for Shortcuts {}

// Keep registrations for the lifetime of the application, including when just
// a pin or a second editor is left. Only recreate the home window on demand.
pub(super) fn install(opened: Task<Result<WindowHandle<Workbench>>>, cx: &mut App) {
    let (tx, rx) = async_channel::bounded(1);
    shortcut::initialize(tx.clone());
    let listener = cx.spawn(async move |cx| {
        let mut home = match opened.await {
            Ok(window) => window,
            Err(err) => {
                eprintln!("Etch 启动失败 {err}");
                cx.update(|cx| cx.quit());
                return;
            }
        };
        cx.update(|cx| cx.activate(true));
        while let Ok(event) = rx.recv().await {
            let invoke = |app: &mut Workbench, w: &mut Window, cx: &mut Context<Workbench>| {
                if app.busy
                    || app.draft.is_some()
                    || app.confirming
                    || app.board.as_ref().is_some_and(|b| b.drag.is_some())
                {
                    return;
                }
                match event {
                    Event::Show => {
                        cx.activate(true);
                        w.activate_window();
                    }
                    Event::Delay => app.dispatch(Command::Delay, w, cx),
                    Event::Capture => app.dispatch(Command::Capture, w, cx),
                }
            };
            if home.update(cx, invoke).is_err()
                && let Ok(window) = cx.update(|cx| open_home(cx, None)).await
            {
                home = window;
                let _ = home.update(cx, invoke);
            }
        }
    });
    let mut keys = Shortcuts {
        #[cfg(not(target_os = "macos"))]
        _tray: shortcut::tray(tx.clone()).ok(),
        tx,
        binding: None,
        alternate: false,
        label: "启用全局快捷键".into(),
        _listener: listener,
        #[cfg(target_os = "linux")]
        portal: None,
    };
    if !shortcut::is_wayland() {
        keys.bind(shortcut::alternate_preferred());
    }
    cx.set_global(keys);
}

impl Workbench {
    pub(super) fn change_key(&mut self, cx: &mut Context<Self>) {
        #[cfg(target_os = "linux")]
        if shortcut::is_wayland() {
            let keys = cx.global_mut::<Shortcuts>();
            if keys.portal.is_some() {
                return;
            }
            let (send, status) = async_channel::bounded(1);
            let tx = keys.tx.clone();
            keys.label = "等待系统授权…".into();
            let listener = cx.spawn(async move |weak, cx| {
                let job = cx.background_spawn(async move { shortcut::portal(tx, send).await });
                if let Ok(label) = status.recv().await {
                    cx.update(|cx| {
                        cx.global_mut::<Shortcuts>().label = format!("全局截图  {label}");
                        cx.refresh_windows();
                    });
                }
                let _ = job.await;
                cx.update(|cx| {
                    let keys = cx.global_mut::<Shortcuts>();
                    keys.label = "重新启用全局快捷键".into();
                    keys.portal = None;
                    cx.refresh_windows();
                });
                let _ = weak.update(cx, |app, cx| {
                    app.message = "请检查系统快捷键授权，或用 Enter 截图".into();
                    cx.notify();
                });
            });
            cx.global_mut::<Shortcuts>().portal = Some(listener);
            cx.notify();
            return;
        }
        let keys = cx.global_mut::<Shortcuts>();
        if keys.bind(!keys.alternate) {
            if shortcut::save_preference(keys.alternate).is_err() {
                self.message = "快捷键已更换，配置保存失败，仅本次运行有效".into();
            }
        } else {
            self.message = if keys.binding.is_some() {
                "快捷键不可用，原有设置已保留"
            } else {
                "快捷键均不可用，仍可按 Enter 截图"
            }
            .into();
        }
        cx.notify();
    }
}

// Some input sources deliver directly to the focused application, bypassing
// the OS hotkey service. Use the same bounded queue and active binding.
fn matches_preset(preset: Preset, key: &str, mods: Modifiers) -> bool {
    if mods.function || mods.platform {
        return false;
    }
    match preset {
        Preset::OptionSpace => mods.alt && !mods.control && !mods.shift && key == "space",
        Preset::ControlShift5 | Preset::ControlShift6 => {
            let (number, shifted) = if preset == Preset::ControlShift5 {
                ("5", "%")
            } else {
                ("6", "^")
            };
            // GPUI on macOS folds Shift into the character for number keys.
            mods.control
                && !mods.alt
                && ((key == number && mods.shift) || (cfg!(target_os = "macos") && key == shifted))
        }
    }
}

impl Shortcuts {
    pub fn forward(&self, e: &KeyDownEvent) -> bool {
        let k = &e.keystroke;
        if self.binding.is_none()
            || e.prefer_character_input
            || !matches_preset(Preset::for_platform(self.alternate), &k.key, k.modifiers)
        {
            return false;
        }
        if !e.is_held {
            let _ = self.tx.try_send(Event::Capture);
        }
        true
    }

    fn bind(&mut self, alternate: bool) -> bool {
        match Registration::bind(self.tx.clone(), alternate, self.binding.as_ref()) {
            Ok((binding, name)) => {
                self.binding = Some(binding);
                self.label = format!("全局截图   {name}    ·    更换");
                self.alternate = alternate;
                true
            }
            Err(_) => {
                if self.binding.is_none() {
                    self.alternate = alternate;
                    self.label = "快捷键不可用  ·  换一个".into();
                }
                false
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Modifiers, Preset, matches_preset};
    #[test]
    fn only_the_selected_chord_is_forwarded() {
        use Preset::*;
        let option = Modifiers {
            alt: true,
            ..Default::default()
        };
        let ctrl = Modifiers {
            control: true,
            ..Default::default()
        };
        let both = Modifiers {
            shift: true,
            ..ctrl
        };
        assert!(matches_preset(OptionSpace, "space", option));
        assert!(!matches_preset(OptionSpace, "space", Default::default()));
        assert!(!matches_preset(ControlShift5, "space", option));
        assert!(matches_preset(ControlShift5, "5", both));
        assert!(matches_preset(ControlShift6, "6", both));
        assert!(!matches_preset(ControlShift5, "5", ctrl));
        assert!(!matches_preset(ControlShift6, "5", both));
        assert_eq!(
            matches_preset(ControlShift5, "%", ctrl),
            cfg!(target_os = "macos")
        );
    }
}
