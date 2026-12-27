use super::{Event, Preset, Sender};
use anyhow::{Context, Result, ensure};
use std::{
    net::Shutdown,
    os::{fd::AsFd, unix::net::UnixStream},
};
use x11rb::{
    connection::Connection,
    protocol::{
        Event as XEvent,
        xproto::{ConnectionExt, GrabMode, ModMask},
    },
};

// A private X connection blocks in wait_for_event without a timer. Closing the
// socket releases all grabs, including partially successful lock-mask variants.
pub struct Registration(UnixStream);
impl Drop for Registration {
    fn drop(&mut self) {
        let _ = self.0.shutdown(Shutdown::Both);
    }
}
impl Registration {
    pub fn bind(
        tx: Sender<Event>,
        alternate: bool,
        _previous: Option<&Self>,
    ) -> Result<(Self, &'static str)> {
        let (conn, idx) = x11rb::connect(None)?;
        let screen = conn.setup().roots[idx].root;
        let min = conn.setup().min_keycode;
        let max = conn.setup().max_keycode;
        let map = conn.get_keyboard_mapping(min, max - min + 1)?.reply()?;
        let symbol = if alternate { b'6' } else { b'5' };
        let offset = map
            .keysyms
            .chunks(map.keysyms_per_keycode as usize)
            .position(|codes| codes.first() == Some(&u32::from(symbol)))
            .context("未找到按键")?;
        let key = min + offset as u8;
        for extra in [
            ModMask::default(),
            ModMask::LOCK,
            ModMask::M2,
            ModMask::LOCK | ModMask::M2,
        ] {
            conn.grab_key(
                false,
                screen,
                ModMask::CONTROL | ModMask::SHIFT | extra,
                key,
                GrabMode::ASYNC,
                GrabMode::ASYNC,
            )?
            .check()?;
        }
        let socket = UnixStream::from(conn.stream().as_fd().try_clone_to_owned()?);
        std::thread::Builder::new()
            .name("etch-shortcut".into())
            .spawn(move || {
                while let Ok(event) = conn.wait_for_event() {
                    if matches!(event,XEvent::KeyPress(e) if e.detail==key) {
                        let _ = tx.try_send(Event::Capture);
                    }
                }
            })?;
        Ok((Self(socket), Preset::for_platform(alternate).label()))
    }
}

pub async fn portal(tx: Sender<Event>, status: Sender<String>) -> Result<()> {
    use ashpd::desktop::global_shortcuts::{GlobalShortcuts, NewShortcut};
    use futures_lite::StreamExt;
    let proxy = GlobalShortcuts::new().await?;
    let session = proxy.create_session(Default::default()).await?;
    let mut stream = proxy.receive_activated().await?;
    let list = proxy
        .list_shortcuts(&session, Default::default())
        .await?
        .response()?;
    let mut label = list
        .shortcuts()
        .iter()
        .find(|s| s.id() == "capture")
        .map(|s| s.trigger_description().to_owned());
    if label.is_none() {
        let keys = [NewShortcut::new("capture", "Etch 截图").preferred_trigger("CTRL+SHIFT+5")];
        let bound = proxy
            .bind_shortcuts(&session, &keys, None, Default::default())
            .await?
            .response()?;
        label = bound
            .shortcuts()
            .iter()
            .find(|s| s.id() == "capture")
            .map(|s| s.trigger_description().to_owned());
    }
    let label = label.context("快捷键未绑定")?;
    ensure!(!label.is_empty(), "快捷键未绑定");
    status.send(label).await?;
    while let Some(event) = stream.next().await {
        if event.shortcut_id() == "capture" {
            let _ = tx.try_send(Event::Capture);
        }
    }
    session.close().await?;
    anyhow::bail!("快捷键服务已关闭")
}
