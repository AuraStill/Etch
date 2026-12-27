//! One frozen monitor at a time. Selection and annotations never mutate the
//! document that was active when a global shortcut arrived.
use super::*;
use etch_engine::Region;
use std::sync::atomic::{AtomicBool, Ordering};

#[derive(Clone, Default)]
pub(super) struct Cancellation(Arc<AtomicBool>);

impl Cancellation {
    pub fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }
    fn cancelled(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

pub(super) enum Outcome {
    Cancel,
    Next,
    Copied(Region),
    Editing,
    LongInPlace,
    Long(Region, etch_engine::Scene, Bounds<Pixels>),
    #[cfg(target_os = "macos")]
    Disconnected,
}

pub(super) struct Overlay {
    pub number: usize,
    pub count: usize,
    pub practice: bool,
    pub flipped: bool,
    reply: async_channel::Sender<Outcome>,
}

impl Overlay {
    pub fn done(&self, result: Outcome) {
        let _ = self.reply.try_send(result);
    }
}

struct Capturing;
impl Global for Capturing {}

impl Workbench {
    pub(super) fn capture(&mut self, practice: bool, w: &mut Window, cx: &mut Context<Self>) {
        if cx.has_global::<Capturing>() {
            self.busy = false;
            self.message = "已有截图进行中".into();
            return;
        }
        cx.set_global(Capturing);
        let parent = WindowHandle::<Self>::new(w.window_handle().window_id());
        self.busy = true;
        let cancel = Cancellation::default();
        self.preparing = Some(cancel.clone());
        self.message = if practice {
            "正在准备示例…"
        } else {
            "正在冻结屏幕…  Esc 取消"
        }
        .into();
        let hide = !practice && screen::needs_hide();
        let fallback = w.display(cx).map(|d| d.id());
        #[cfg(any(target_os = "windows", target_os = "macos"))]
        let previous = etch_platform::focus_owner();
        #[cfg(target_os = "macos")]
        if hide {
            cx.hide();
        }
        cx.spawn(async move |_, cx| {
            #[cfg(not(target_os = "macos"))]
            let hidden = if hide { hide_windows(cx) } else { Vec::new() };
            if hide {
                cx.background_executor()
                    .timer(Duration::from_millis(300))
                    .await;
            }
            let result = capture_loop(cx, practice, fallback, parent, cancel).await;
            #[cfg(not(target_os = "macos"))]
            for handle in hidden {
                let _ = handle.update(cx, |_, w, _| {
                    #[cfg(target_os = "windows")]
                    etch_platform::window::set_hidden(w, false);
                    #[cfg(target_os = "linux")]
                    w.activate_window();
                });
            }
            cx.update(|cx| {
                cx.remove_global::<Capturing>();
            });
            let _ = parent.update(cx, |app, w, cx| {
                app.busy = false;
                app.preparing = None;
                let restore = matches!(result, Ok(Outcome::Copied(_) | Outcome::Cancel));
                if result.is_err() || (hide && restore) {
                    cx.activate(true);
                    w.activate_window();
                }
                #[cfg(any(target_os = "windows", target_os = "macos"))]
                if restore && previous != 0 {
                    w.defer(cx, move |_, _| etch_platform::restore_focus(previous));
                }
                app.message = match result {
                    Ok(Outcome::Copied(r)) => format!("已复制  {} × {}", r.w, r.h),
                    Ok(Outcome::LongInPlace) => scroll::READY.into(),
                    Ok(_) => String::new(),
                    Err(err) => err.to_string(),
                };
                cx.notify();
            });
        })
        .detach();
        cx.notify();
    }

    pub(super) fn overlay_action(
        &mut self,
        cmd: Command,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(overlay) = &self.overlay else {
            return false;
        };
        let Some(board) = &mut self.board else {
            return true;
        };
        if board.drag.is_some() {
            if matches!(cmd, Command::Cancel | Command::Close) {
                board.drag = None;
            }
            return true;
        }
        match cmd {
            Command::Cancel if self.confirming => self.confirming = false,
            Command::Cancel if board.crop.is_some() && !board.editor.has_changes() => {
                board.crop = None;
                self.tool = Tool::Crop;
                self.message.clear();
            }
            Command::Close | Command::Cancel => {
                if board.editor.has_changes() {
                    self.confirming = true;
                } else {
                    overlay.done(Outcome::Cancel);
                }
            }
            Command::Discard => overlay.done(Outcome::Cancel),
            Command::Long => {
                if let Some(area) = board.crop {
                    if area.w < 96 || area.h < 128 {
                        self.message = "请扩大选区，长截图至少需要 96 × 128 像素".into();
                    } else {
                        let rect = board.bounds(area);
                        overlay.done(Outcome::Long(area, board.editor.scene().clone(), rect));
                    }
                }
            }
            Command::NextScreen => overlay.done(Outcome::Next),
            Command::Edit => {
                // Retain the source and path Arcs until the destination opens.
                let editor = board.editor.clone();
                let crop = board.crop;
                let id = w.display(cx).map(|d| d.id());
                let bounds = Bounds::centered(id, size(px(1000.), px(690.)), cx);
                self.busy = true;
                cx.spawn(async move |weak, cx| {
                    let result = cx
                        .open_window(
                            WindowOptions {
                                display_id: id,
                                window_bounds: Some(WindowBounds::Windowed(bounds)),
                                window_min_size: Some(size(px(660.), px(510.))),
                                app_id: Some("com.etch.screenshot.preview".into()),
                                ..Default::default()
                            },
                            move |w, cx| {
                                w.set_window_title("Etch · 编辑截图");
                                cx.new(|cx| {
                                    let mut app = Self::new(w, false, cx);
                                    let mut board = Board::new(editor);
                                    board.crop = crop;
                                    app.board = Some(board);
                                    app.tool = Tool::Arrow;
                                    app
                                })
                            },
                        )
                        .await;
                    let _ = weak.update(cx, |this, cx| {
                        this.busy = false;
                        if result.is_ok() {
                            if let Some(layer) = &this.overlay {
                                layer.done(Outcome::Editing);
                            }
                        } else {
                            this.message = "无法打开编辑器，仍可直接复制".into();
                        }
                        cx.notify();
                    });
                })
                .detach();
            }
            _ => return false,
        }
        true
    }
}

async fn capture_loop(
    cx: &mut AsyncApp,
    practice: bool,
    fallback: Option<DisplayId>,
    parent: WindowHandle<Workbench>,
    cancel: Cancellation,
) -> Result<Outcome> {
    let mut last = None;
    loop {
        let token = cancel.clone();
        let preparation = cx
            .background_spawn(async move {
                anyhow::ensure!(!token.cancelled(), "截图已取消");
                let monitor = screen::resolve(last)?;
                anyhow::ensure!(!token.cancelled(), "截图已取消");
                let image = if practice {
                    image::load_from_memory(POSTER)?.into_rgba8()
                } else {
                    monitor.capture()?
                };
                anyhow::ensure!(!token.cancelled(), "截图已取消");
                let editor = Editor::new(image)?;
                Ok::<_, anyhow::Error>((monitor.display, Board::prepare_capture(editor)?))
            })
            .await;
        // A pending OS permission dialog can outlive the user's request.
        if cancel.cancelled() {
            return Ok(Outcome::Cancel);
        }
        if last.is_none() {
            parent.update(cx, |app, _, _| app.preparing = None)?;
        }
        let (monitor, prepared) = preparation?;
        let id = monitor.id;
        let options = cx.update(|app| overlay_options(app, &monitor, fallback))?;
        let display_id = options.display_id;
        let (reply, receiver) = async_channel::bounded(1);
        let overlay = Overlay {
            number: monitor.number,
            count: monitor.count,
            practice,
            flipped: false,
            reply,
        };
        let child = cx
            .open_window(options, move |window, cx| {
                window.set_window_title("Etch · 框选截图");
                #[cfg(target_os = "macos")]
                if !etch_platform::configure_overlay(window, id) {
                    overlay.done(Outcome::Disconnected);
                }
                cx.new(|cx| {
                    let mut app = Workbench::new(window, false, cx);
                    app.overlay = Some(overlay);
                    app.board = Some(Board::pin(prepared));
                    app
                })
            })
            .await
            .context("无法建立截图窗口，请检查显示器并重试")?;
        child.update(cx, |_, w, cx| {
            cx.activate(true);
            w.activate_window();
            #[cfg(target_os = "linux")]
            w.on_next_frame(|w, _| etch_platform::window::focus_overlay(w));
        })?;
        let outcome = receiver.recv().await.unwrap_or(Outcome::Cancel);
        let _ = child.update(cx, |app, w, _| {
            if let Some(mut b) = app.board.take() {
                b.invalidate(w);
            }
            w.remove_window();
        });
        match outcome {
            Outcome::Long(area, scene, rect) => {
                let src = etch_platform::scroll::Source {
                    display: id,
                    dimensions: scene.dimensions(),
                    area,
                    practice,
                };
                let first = cx
                    .background_spawn(async move {
                        let pixels = scene.output(area)?;
                        drop(scene);
                        Ok::<_, anyhow::Error>(Arc::unwrap_or_clone(pixels))
                    })
                    .await?;
                return scroll::show(cx, parent, display_id, rect, src, first).await;
            }
            Outcome::Next => {
                last = Some(id);
            }
            #[cfg(target_os = "macos")]
            Outcome::Disconnected => anyhow::bail!("显示器已断开，请重新截图"),
            other => return Ok(other),
        }
    }
}

fn overlay_options(
    cx: &App,
    monitor: &screen::Display,
    _fallback: Option<DisplayId>,
) -> Result<WindowOptions> {
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    let (display_id, bounds) = {
        let target = cx
            .displays()
            .into_iter()
            .find(|d| u64::from(d.id()) as u32 == monitor.id)
            .context("显示器已变更，请重新截图")?;
        (Some(target.id()), target.bounds())
    };
    #[cfg(target_os = "linux")]
    let (display_id, bounds) = {
        let (x, y, width, height) = monitor.bounds;
        let bounds = Bounds::new(
            point(px(x as f32), px(y as f32)),
            size(px(width as f32), px(height as f32)),
        );
        let display = cx.displays().into_iter().find(|d| d.bounds() == bounds);
        (display.map(|d| d.id()).or(_fallback), bounds)
    };
    let desktop = etch_platform::shortcut::Desktop::current();
    let fullscreen = desktop.fullscreen();
    let kind = if desktop == etch_platform::shortcut::Desktop::X11 {
        WindowKind::PopUp
    } else {
        WindowKind::Normal
    };
    Ok(WindowOptions {
        window_bounds: Some(if fullscreen {
            WindowBounds::Fullscreen(bounds)
        } else {
            WindowBounds::Windowed(bounds)
        }),
        display_id,
        kind,
        app_id: Some("com.etch.screenshot.preview".into()),
        titlebar: None,
        is_movable: false,
        is_resizable: false,
        is_minimizable: false,
        ..Default::default()
    })
}

#[cfg(not(target_os = "macos"))]
fn hide_windows(cx: &mut AsyncApp) -> Vec<AnyWindowHandle> {
    // Run after the triggering window's update has returned, so it is included.
    cx.update(|app| app.windows())
        .into_iter()
        .filter(|handle| {
            handle
                .update(cx, |_, w, _| {
                    #[cfg(target_os = "windows")]
                    {
                        etch_platform::window::set_hidden(w, true)
                    }
                    #[cfg(target_os = "linux")]
                    {
                        let visible =
                            etch_platform::window::mapped(w).unwrap_or_else(|| w.is_visible());
                        if visible {
                            w.minimize_window();
                        }
                        visible
                    }
                })
                .unwrap_or(false)
        })
        .collect()
}
