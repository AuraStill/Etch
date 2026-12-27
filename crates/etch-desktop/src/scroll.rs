use super::*;
use capture::Outcome;
use etch_platform::scroll::Controller;
use etch_platform::scroll::{Action, Event, Source};

pub(super) struct Hud {
    focus: FocusHandle,
    actions: Controller,
    reply: async_channel::Sender<Option<RgbaImage>>,
    preview: Option<Arc<RenderImage>>,
    hint: String,
    height: u32,
    paused: bool,
    closing: bool,
    failed: bool,
    finishing: bool,
    practice: bool,
}
impl Hud {
    #[cfg(all(target_os = "macos", feature = "soak"))]
    pub(super) fn probe_height(&self) -> Result<u32> {
        anyhow::ensure!(!self.failed && !self.paused, "stream interrupted");
        Ok(self.height)
    }

    pub(super) fn send(&mut self, a: Action, cx: &mut Context<Self>) {
        if self.finishing {
            return;
        }
        if self.failed {
            let _ = self.reply.try_send(None);
        } else if a == Action::Cancel && !self.closing {
            self.closing = true;
            let _ = self.actions.try_send(Action::Pause);
        } else if a == Action::Cancel {
            let _ = self.actions.try_send(a);
            let _ = self.reply.try_send(None);
        } else {
            self.closing = false;
            if self.actions.try_send(a).is_ok() && a == Action::Finish {
                self.finishing = true;
                self.hint = "正在整理已拼接内容…".into();
            }
        }
        cx.notify();
    }
    fn button(&self, label: &'static str, a: Action, cx: &mut Context<Self>) -> impl IntoElement {
        let primary = a == Action::Finish;
        div()
            .id(label)
            .role(accesskit::Role::Button)
            .aria_label(label)
            .focusable()
            .tab_stop(true)
            .px_2()
            .py_2()
            .rounded_md()
            .cursor_pointer()
            .bg(rgb(if primary { 0x60efb4 } else { 0x243235 }))
            .text_color(rgb(if primary { 0x07221b } else { 0xe6f5f3 }))
            .focus_visible(|el| el.border_1().border_color(rgb(0x58cbff)))
            .hover(|el| el.opacity(0.8))
            .on_click(cx.listener(move |this, _, w, cx| {
                this.focus.focus(w, cx);
                this.send(a, cx);
            }))
            .child(label)
    }
}
impl Render for Hud {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let hint = if self.closing {
            "放弃已拼接的内容？"
        } else {
            &self.hint
        };
        let toggle = if self.paused {
            Action::Resume
        } else {
            Action::Pause
        };
        div()
            .track_focus(&self.focus)
            .size_full()
            .bg(rgb(0x101a1c))
            .text_color(rgb(0xe7f4f2))
            .text_size(px(13.))
            .flex()
            .flex_col()
            .p_3()
            .gap_2()
            .on_key_down(cx.listener(move |this, e: &KeyDownEvent, w, cx| {
                if e.is_held {
                    return;
                }
                let a = match e.keystroke.key.as_str() {
                    "escape" => Action::Cancel,
                    "w" if cfg!(target_os = "macos") && e.keystroke.modifiers.platform => {
                        Action::Cancel
                    }
                    "enter" if this.focus.is_focused(w) => Action::Finish,
                    "space" if this.focus.is_focused(w) => toggle,
                    "up" if this.practice => Action::Step(-1),
                    "down" if this.practice => Action::Step(1),
                    "tab" => {
                        if e.keystroke.modifiers.shift {
                            w.focus_prev(cx)
                        } else {
                            w.focus_next(cx)
                        };
                        return;
                    }
                    _ => return,
                };
                this.send(a, cx);
                cx.stop_propagation();
            }))
            .child(
                div()
                    .flex()
                    .justify_between()
                    .when(cfg!(target_os = "macos"), |el| {
                        el.child(div().text_color(rgb(0xa9bfbc)).child("⠿"))
                            .cursor_move()
                            .on_mouse_down(MouseButton::Left, |_, w, cx| {
                                w.start_window_move();
                                cx.stop_propagation();
                            })
                    })
                    .child(if self.practice {
                        "长截图练习"
                    } else {
                        "滚动长截图"
                    })
                    .child(
                        div()
                            .text_color(rgb(0x66f6b2))
                            .child(format!("已拼接 {} px", self.height)),
                    ),
            )
            .child(
                div()
                    .flex_1()
                    .min_h_0()
                    .relative()
                    .overflow_hidden()
                    .bg(rgb(0x081012))
                    .rounded_md()
                    .when_some(self.preview.clone(), |el, image| {
                        el.child(
                            img(image)
                                .absolute()
                                .inset_0()
                                .size_full()
                                .min_h_0()
                                .min_w_0()
                                .object_fit(ObjectFit::Contain),
                        )
                    }),
            )
            .child(
                div()
                    .min_h(px(36.))
                    .text_color(rgb(0xb4cfca))
                    .id("scroll-status")
                    .role(accesskit::Role::Status)
                    .aria_label(format!("已拼接 {} 像素 · {hint}", self.height))
                    .child(hint.to_owned()),
            )
            .child(if self.failed {
                div().child(self.button("关闭", Action::Cancel, cx))
            } else if self.closing {
                div()
                    .flex()
                    .gap_2()
                    .child(self.button("继续", Action::Resume, cx))
                    .child(self.button("放弃长图", Action::Cancel, cx))
            } else {
                div()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(
                        div()
                            .flex()
                            .gap_1()
                            .when(
                                self.practice
                                    || etch_platform::shortcut::Desktop::current()
                                        .can_request_scroll(),
                                |el| {
                                    el.child(self.button("自动 ↑", Action::Auto(-1), cx))
                                        .child(self.button("自动 ↓", Action::Auto(1), cx))
                                },
                            )
                            .child(self.button(
                                if self.paused { "继续" } else { "暂停" },
                                toggle,
                                cx,
                            )),
                    )
                    .child(
                        div()
                            .flex()
                            .gap_2()
                            .child(self.button("退出", Action::Cancel, cx))
                            .child(self.button("完成并编辑 ↵", Action::Finish, cx)),
                    )
            })
    }
}

// Work in display-local logical points. Include the title bar and leave room
// for window-manager decorations when finding a free corner.
fn hud_origin(screen: Size<Pixels>, selection: Bounds<Pixels>) -> Option<Point<Pixels>> {
    let occupied = size(px(264.), px(410.));
    let right = screen.width - occupied.width - px(8.);
    let bottom = screen.height - occupied.height - px(8.);
    if right < px(8.) || bottom < px(36.) {
        return None;
    }
    [
        point(right, px(36.)),
        point(px(8.), px(36.)),
        point(right, bottom),
        point(px(8.), bottom),
    ]
    .into_iter()
    .find(|&p| !Bounds::new(p, occupied).intersects(&selection))
}
pub(super) const READY: &str = "长图已生成 · 滚轮缩放，中键平移";

pub(super) async fn show(
    cx: &mut AsyncApp,
    parent: WindowHandle<Workbench>,
    display_id: Option<DisplayId>,
    rect: Bounds<Pixels>,
    source: Source,
    first: RgbaImage,
) -> Result<Outcome> {
    let (hud_display, bounds, overlap) = cx.update(|cx| {
        let displays = cx.displays();
        let hud_size = size(px(252.), px(370.));
        if let Some(d) = displays.iter().find(|d| Some(d.id()) == display_id) {
            let screen = d.bounds();
            if let Some(p) = hud_origin(screen.size, rect) {
                return (display_id, Bounds::new(screen.origin + p, hud_size), false);
            }
            if let Some(other) = displays
                .iter()
                .find(|other| other.id() != d.id() && other.bounds() != screen)
            {
                let id = Some(other.id());
                return (id, Bounds::centered(id, hud_size, cx), false);
            }
        }
        (display_id, Bounds::centered(display_id, hud_size, cx), true)
    });
    let warn_position = !source.practice
        && cfg!(target_os = "linux")
        && (overlap || etch_platform::shortcut::is_wayland());
    let (reply, rx) = async_channel::bounded(1);
    let (actions, events) = etch_platform::scroll::start(source, first)?;
    if warn_position {
        actions.try_send(Action::Pause)?;
    }
    let hud = cx
        .open_window(
            WindowOptions {
                display_id: hud_display,
                window_bounds: Some(WindowBounds::Windowed(bounds)),
                kind: WindowKind::Floating,
                is_resizable: false,
                is_minimizable: false,
                ..Default::default()
            },
            move |w, cx| {
                w.set_window_title("Etch · 长截图");
                #[cfg(target_os = "macos")]
                etch_platform::configure_scroll_panel(w);
                #[cfg(target_os = "windows")]
                let _ = etch_platform::window::exclude_hud(w);
                cx.new(|cx: &mut Context<Hud>| {
                    let focus = cx.focus_handle();
                    focus.focus(w, cx);
                    let weak = cx.weak_entity();
                    w.on_window_should_close(cx, move |_, cx| {
                        let _ = weak.update(cx, |this, cx| this.send(Action::Cancel, cx));
                        false
                    });
                    Hud {
                        focus,
                        actions,
                        reply,
                        preview: None,
                        hint: "正在准备…".into(),
                        height: source.area.h,
                        paused: false,
                        closing: false,
                        failed: false,
                        finishing: false,
                        practice: source.practice,
                    }
                })
            },
        )
        .await?;
    let reader = cx.spawn(async move |cx| {
        while let Ok(event) = events.recv().await {
            if hud
                .update(cx, |this, w, cx| {
                    match event {
                        Event::Progress {
                            preview,
                            height,
                            hint,
                            paused,
                        } => {
                            this.height = height;
                            this.hint = if warn_position && paused && hint.starts_with("已暂停")
                            {
                                "请将浮窗移出选区后继续，以免录入长图".into()
                            } else {
                                hint
                            };
                            this.paused = paused;
                            if let Some(mut image) = preview {
                                for p in image.pixels_mut() {
                                    p.0.swap(0, 2);
                                }
                                let frame = Arc::new(RenderImage::new([image::Frame::new(image)]));
                                if let Some(old) = this.preview.replace(frame) {
                                    let _ = w.drop_image(old);
                                }
                            }
                        }
                        Event::Done(pixels) => {
                            let _ = this.reply.try_send(Some(pixels));
                        }
                        Event::Error(error) => {
                            this.hint = error;
                            this.finishing = false;
                            this.failed = true;
                            this.closing = false;
                        }
                    }
                    cx.notify();
                })
                .is_err()
            {
                break;
            }
        }
    });
    let output = rx.recv().await.ok().flatten();
    drop(reader);
    let _ = hud.update(cx, |this, w, _| {
        if let Some(old) = this.preview.take() {
            let _ = w.drop_image(old);
        }
        w.remove_window();
    });
    let Some(pixels) = output else {
        return Ok(Outcome::Cancel);
    };
    // A new editor window and renderer are costly on repeated captures.
    // Only reuse the initiating empty home on the same display. Never
    // replace an open document, a pin, preferences, or an in-progress draft.
    let mut pending = Some(Editor::from_capture(pixels)?);
    let _ = parent.update(cx, |app, w, cx| {
        if !app.pinned
            && app.board.is_none()
            && !app.library
            && app.draft.is_none()
            && app.overlay.is_none()
            && display_id.is_some()
            && w.display(cx).map(|d| d.id()) == display_id
        {
            app.board = pending.take().map(Board::new);
            app.tool = Tool::Arrow;
            app.focus.focus(w, cx);
            cx.activate(true);
            w.activate_window();
            cx.notify();
        }
    });
    let Some(editor) = pending else {
        return Ok(Outcome::LongInPlace);
    };
    let child = open_home_async(cx, editor, display_id).await?;
    child.update(cx, |_, w, cx| {
        cx.activate(true);
        w.activate_window();
    })?;
    Ok(Outcome::Editing)
}

async fn open_home_async(
    cx: &mut AsyncApp,
    editor: Editor,
    id: Option<DisplayId>,
) -> Result<WindowHandle<Workbench>> {
    let bounds = cx.update(|cx| Bounds::centered(id, size(px(1000.), px(690.)), cx));
    cx.open_window(
        WindowOptions {
            display_id: id,
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            window_min_size: Some(size(px(660.), px(510.))),
            ..Default::default()
        },
        move |w, cx| {
            w.set_window_title("Etch · 编辑长图");
            cx.new(|cx| {
                let mut app = Workbench::new(w, false, cx);
                app.board = Some(Board::new(editor));
                app.tool = Tool::Arrow;
                app.message = READY.into();
                app
            })
        },
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::hud_origin;
    use gpui::{Bounds, point, px, size};
    #[test]
    fn avoids_selection_or_requests_another_screen() {
        let screen = size(px(1360.), px(800.));
        let full = Bounds::new(point(px(0.), px(0.)), screen);
        assert!(hud_origin(screen, full).is_none());
        for x in [0., 400., 690.] {
            for y in [0., 300.] {
                let crop = Bounds::new(point(px(x), px(y)), size(px(670.), px(500.)));
                let pos = hud_origin(screen, crop).unwrap();
                assert!(!crop.intersects(&Bounds::new(pos, size(px(264.), px(410.)))));
            }
        }
    }
}
