#![cfg_attr(
    all(target_os = "windows", not(debug_assertions)),
    windows_subsystem = "windows"
)]
mod canvas;
mod capture;
mod editing;
mod input;
mod library;
mod palette;
use library::{Library, Setting};
mod reader;
mod scroll;
mod shortcuts;
#[cfg(all(target_os = "macos", feature = "soak"))]
mod soak;
mod ui;
use anyhow::{Context as _, Result};
use canvas::Board;
use etch_engine::{CaptureSource, Editor, LabelSpec, LayerId, Tool};
use etch_platform::screen;
use gpui::{prelude::*, *};
use image::RgbaImage;
use std::{path::PathBuf, sync::Arc, time::Duration};

const POSTER: &[u8] = include_bytes!("../../../native/Sources/EtchKit/Abyss/poster.png");
const MARK: &[u8] = include_bytes!("../../../native/Sources/EtchKit/Abyss/mark.png");
const COLORS: [(u32, &str); 6] = [
    (0xff5346, "红色"),
    (0xffbe35, "黄色"),
    (0x1dd898, "绿色"),
    (0x428bff, "蓝色"),
    (0xffffff, "白色"),
    (0x162028, "黑色"),
];

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Command {
    Capture,
    Practice,
    Settings(Setting),
    Recognize,
    Review,
    CopyText,
    Long,
    ChangeKey,
    FinishText,
    EditText,
    Delete,
    Nudge(i32, i32),
    Cycle(bool),
    Size(i16),
    NextScreen,
    Full,
    Edit,
    Discard,
    Delay,
    Open,
    Sample,
    Paste,
    Pin,
    Home,
    Save,
    Copy,
    Undo,
    Redo,
    ResetCrop,
    Fit,
    ZoomIn,
    ZoomOut,
    Tool(Tool),
    Color(etch_engine::Color),
    Palette,
    ApplyColor(bool),
    Width(u8),
    Close,
    Cancel,
}

enum Input {
    File(PathBuf),
    #[cfg(target_os = "macos")]
    Bytes(Vec<u8>),
    #[cfg(not(target_os = "macos"))]
    Clipboard,
    Poster,
}

struct Artwork {
    mark: Arc<Image>,
    poster: Arc<Image>,
}
impl Global for Artwork {}

struct Workbench {
    focus: FocusHandle,
    board: Option<Board>,
    tool: Tool,
    library: bool,
    color: etch_engine::Color,
    palette: Option<palette::Palette>,
    font_size: u16,
    draft: Option<input::Draft>,
    after_label: Option<Command>,
    step_queue: std::collections::VecDeque<LabelSpec>,
    width: u8,
    message: String,
    busy: bool,
    confirming: bool,
    countdown: Option<Task<()>>,
    pinned: bool,
    overlay: Option<capture::Overlay>,
    preparing: Option<capture::Cancellation>,
}

impl Workbench {
    fn new(window: &mut Window, pinned: bool, cx: &mut Context<Self>) -> Self {
        let focus = cx.focus_handle();
        focus.focus(window, cx);
        let weak = cx.weak_entity();
        window.on_window_should_close(cx, move |window, cx| {
            weak.update(cx, |this, cx| {
                if this.draft.is_some() {
                    this.message = "请先完成或取消文字编辑".into();
                    cx.notify();
                    return false;
                }
                if this.overlay.is_some() {
                    this.dispatch(Command::Close, window, cx);
                    return false;
                }
                if this.busy || this.confirming {
                    return false;
                }
                if !this.board.as_ref().is_some_and(Board::has_changes) {
                    this.release_board(window);
                    return true;
                }
                this.confirm(Command::Close, window, cx);
                false
            })
            .unwrap_or(true)
        });
        Self {
            focus,
            pinned,
            overlay: None,
            preparing: None,
            board: None,
            tool: Tool::Crop,
            library: false,
            color: editing::ink(0),
            palette: None,
            font_size: cx.global::<Library>().0.current.settings.size,
            draft: None,
            after_label: None,
            step_queue: std::collections::VecDeque::new(),
            width: 4,
            message: String::new(),
            busy: false,
            confirming: false,
            countdown: None,
        }
    }

    fn release_board(&mut self, window: &mut Window) {
        if let Some(mut board) = self.board.take() {
            board.invalidate(window);
        }
    }

    fn enabled(&self, cmd: Command) -> bool {
        if self.palette.is_some() {
            return matches!(cmd, Command::ApplyColor(_) | Command::Cancel);
        }
        if let Some(reader) = self.reader() {
            if let Some(d) = &self.draft {
                return !d.composing() && matches!(cmd, Command::Cancel | Command::FinishText);
            }
            return matches!(cmd, Command::Cancel | Command::Close)
                || (reader.failed && cmd == Command::Recognize)
                || (reader.layout.is_some()
                    && matches!(
                        cmd,
                        Command::Full | Command::Review | Command::CopyText | Command::Cycle(_)
                    ));
        }
        if self.confirming && self.overlay.is_some() {
            return matches!(cmd, Command::Cancel | Command::Discard);
        }
        if self.busy && self.draft.is_some() {
            return matches!(
                cmd,
                Command::Tool(_) | Command::Copy | Command::Undo | Command::Cancel
            );
        }
        if self.busy || self.confirming {
            return cmd == Command::Cancel
                && (self.countdown.is_some() || self.preparing.is_some());
        }
        use Command::*;
        if let Some(d) = &self.draft {
            return !d.composing()
                && matches!(cmd, FinishText | Cancel | Color(_) | Size(_) | Palette);
        }
        match cmd {
            Settings(_) => return self.board.is_none(),
            Recognize => {
                return self
                    .board
                    .as_ref()
                    .is_some_and(|b| self.overlay.is_none() || b.crop.is_some());
            }
            FinishText | Review | CopyText => return false,
            Cycle(_) => {
                return !self.pinned
                    && self.board.as_ref().is_some_and(|b| {
                        b.editor.last().is_some() && (self.overlay.is_none() || b.crop.is_some())
                    });
            }
            EditText => {
                return self.board.as_ref().is_some_and(|b| {
                    matches!(
                        b.selected.and_then(|id| b.editor.tool(id)),
                        Some(
                            etch_engine::Tool::Text
                                | etch_engine::Tool::Note
                                | etch_engine::Tool::Step
                        )
                    )
                });
            }
            Delete | Nudge(..) => return self.board.as_ref().is_some_and(|b| b.selected.is_some()),
            Size(_) => {
                return matches!(
                    self.tool,
                    etch_engine::Tool::Text | etch_engine::Tool::Note | etch_engine::Tool::Step
                );
            }
            _ => {}
        }
        if let Some(overlay) = &self.overlay {
            let Some(board) = self.board.as_ref() else {
                return false;
            };
            return match cmd {
                Long => board.crop.is_some() && board.editor.last().is_none(),
                Close | Cancel | Full => true,
                Copy | Edit | Color(_) | Width(_) | Palette => board.crop.is_some(),
                Tool(t) => {
                    t == etch_engine::Tool::Crop
                        || (t != etch_engine::Tool::Pan && board.crop.is_some())
                }
                Undo => board.editor.can_undo(),
                Redo => board.editor.can_redo(),
                NextScreen => {
                    overlay.count > 1 && !board.editor.has_changes() && board.crop.is_none()
                }
                ResetCrop => board.crop.is_some(),
                _ => false,
            };
        }
        if self.pinned {
            return matches!(cmd, Close | Cancel | Copy | Save | ZoomIn | ZoomOut | Fit);
        }
        match cmd {
            Close | Capture | Practice | Delay | Sample | Paste | Open | Cancel => true,
            ChangeKey => true,
            Long | NextScreen | Edit | Discard => false,
            Undo => self.board.as_ref().is_some_and(|b| b.editor.can_undo()),
            Redo => self.board.as_ref().is_some_and(|b| b.editor.can_redo()),
            ResetCrop => self.board.as_ref().is_some_and(|b| b.crop.is_some()),
            _ => self.board.is_some(),
        }
    }

    fn confirm(&mut self, cmd: Command, window: &mut Window, cx: &mut Context<Self>) {
        self.confirming = true;
        let prompt = window.prompt(
            PromptLevel::Warning,
            "要放弃当前修改吗？",
            Some("继续会关闭尚未保存的标注或选区。"),
            &["继续编辑", "放弃修改"],
            cx,
        );
        cx.spawn_in(window, async move |this, cx| {
            let discard = prompt.await == Ok(1);
            let _ = this.update_in(cx, |app, w, cx| {
                app.confirming = false;
                if discard {
                    app.execute(cmd, w, cx);
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn dispatch(&mut self, cmd: Command, w: &mut Window, cx: &mut Context<Self>) {
        if !self.enabled(cmd)
            || (self.board.as_ref().is_some_and(|b| b.drag.is_some())
                && !matches!(cmd, Command::Close | Command::Cancel))
        {
            return;
        }
        if self.busy && self.draft.is_some() {
            self.after_label = Some(cmd);
            return;
        }
        if cmd == Command::Palette {
            self.palette = Some(palette::Palette::from(self.color));
            self.focus.focus(w, cx);
            cx.notify();
            return;
        }
        if let Some(p) = self.palette.take() {
            if let Command::ApplyColor(save) = cmd {
                let c = p.color();
                self.dispatch(Command::Color(c), w, cx);
                if save {
                    self.save_color(c, cx);
                }
            }
            self.focus.focus(w, cx);
            cx.notify();
            return;
        }
        if self.reader().is_some() {
            self.read_command(cmd, w, cx);
            return;
        }
        if self.edit_action(cmd, w, cx) {
            cx.notify();
            return;
        }
        if self.overlay.is_some() && self.overlay_action(cmd, w, cx) {
            cx.notify();
            return;
        }
        if self.board.as_ref().is_some_and(Board::has_changes)
            && matches!(
                cmd,
                Command::Home | Command::Paste | Command::Open | Command::Sample | Command::Close
            )
        {
            self.confirm(cmd, w, cx);
        } else {
            self.execute(cmd, w, cx);
        }
    }

    fn execute(&mut self, cmd: Command, w: &mut Window, cx: &mut Context<Self>) {
        use Command::*;
        self.message.clear();
        if cmd == Command::Cancel
            && let Some(b) = self.board.as_mut()
            && b.drag.take().is_some()
        {
            cx.notify();
            return;
        }
        match cmd {
            Settings(action) => self.setting(action, w, cx),
            Cancel if self.library => self.setting(Setting::Open, w, cx),
            Recognize => {
                if cx.global::<Library>().0.current.settings.ocr {
                    self.recognize(w, cx)
                } else {
                    self.message = "请在首页「历史与设置」启用本地识字".into();
                }
            }
            Review | CopyText => {}
            ChangeKey => self.change_key(cx),
            Close => {
                self.release_board(w);
                w.remove_window();
            }
            Full => {
                if let Some(b) = self.board.as_mut() {
                    b.selected = None;
                    b.crop = Some(b.editor.scene().full());
                    self.tool = etch_engine::Tool::Crop;
                }
            }
            Long | NextScreen | Edit | Discard | EditText | FinishText | Size(_) | Delete
            | Nudge(..) | Cycle(_) => {}
            Practice => self.capture(true, w, cx),
            Cancel if self.pinned => {
                self.release_board(w);
                w.remove_window();
            }
            Home => {
                self.release_board(w);
                self.focus.focus(w, cx);
            }
            Pin => self.pin(w.scale_factor(), cx),
            #[cfg(not(target_os = "macos"))]
            Paste => self.load(Input::Clipboard, w, cx),
            #[cfg(target_os = "macos")]
            Paste => {
                let bytes = cx.read_from_clipboard().and_then(|item| {
                    item.entries.into_iter().find_map(|e| match e {
                        ClipboardEntry::Image(img) => Some(img.bytes),
                        _ => None,
                    })
                });
                if let Some(bytes) = bytes {
                    self.load(Input::Bytes(bytes), w, cx);
                } else {
                    self.message = "剪贴板里没有图片，请复制图片或打开文件".into();
                }
            }
            Open => {
                self.busy = true;
                let picker = cx.prompt_for_paths(PathPromptOptions {
                    files: true,
                    directories: false,
                    multiple: false,
                    prompt: Some("打开图片".into()),
                });
                cx.spawn_in(w, async move |this, cx| {
                    let choice = picker.await;
                    let _ = this.update_in(cx, |app, w, cx| {
                        app.busy = false;
                        match choice {
                            Ok(Ok(Some(mut files))) => {
                                if let Some(path) = files.pop() {
                                    app.load(Input::File(path), w, cx);
                                }
                            }
                            Ok(Ok(None)) => {}
                            _ => app.message = "无法打开文件选择器".into(),
                        }
                        cx.notify();
                    });
                })
                .detach();
            }
            Delay => {
                self.busy = true;
                self.countdown = Some(cx.spawn_in(w, async move |this, cx| {
                    for n in (1..=3).rev() {
                        let running = this.update(cx, |app, cx| {
                            if app.busy {
                                app.message = format!("{n} 秒后截图 · Esc 取消");
                                cx.notify();
                            }
                            app.busy
                        });
                        if !matches!(running, Ok(true)) {
                            return;
                        }
                        cx.background_executor()
                            .timer(Duration::from_millis(if n == 1 && screen::needs_hide() {
                                700
                            } else {
                                1000
                            }))
                            .await;
                    }
                    let _ = this.update_in(cx, |app, w, cx| {
                        app.countdown = None;
                        app.capture(false, w, cx);
                    });
                }));
            }
            Capture => self.capture(false, w, cx),
            Sample => self.load(Input::Poster, w, cx),
            Copy | Save => self.export(cmd == Save, cx),
            Tool(t) => {
                self.tool = t;
                if let Some(b) = self.board.as_mut() {
                    b.selected = None;
                }
                self.focus.focus(w, cx);
                if matches!(
                    t,
                    etch_engine::Tool::Text | etch_engine::Tool::Step | etch_engine::Tool::Note
                ) {
                    cx.background_spawn(async { etch_engine::warm_fonts() })
                        .detach();
                }
            }
            Color(i) => self.color = i,
            Palette | ApplyColor(_) => {}
            Width(n) => self.width = n,
            Undo | Redo => {
                if let Some(b) = &mut self.board
                    && let Some(damage) = b.editor.history(cmd == Redo)
                {
                    b.selected = None;
                    b.invalidate_area(w, damage);
                }
            }
            ResetCrop => {
                if let Some(b) = &mut self.board {
                    b.selected = None;
                    b.crop = None;
                    self.tool = etch_engine::Tool::Crop;
                }
            }
            Cancel => {
                if self.countdown.take().is_some() {
                    self.busy = false;
                } else if let Some(preparing) = self.preparing.take() {
                    preparing.cancel();
                    self.message = "正在取消截图…".into();
                } else if let Some(b) = &mut self.board
                    && b.crop.take().is_none()
                {
                    self.tool = etch_engine::Tool::Pan;
                }
            }
            Fit | ZoomIn | ZoomOut => {
                if let Some(b) = &mut self.board {
                    if cmd == Fit {
                        b.view.fit();
                    } else {
                        b.view
                            .zoom(b.view.center(), if cmd == ZoomIn { 1.25 } else { 0.8 });
                    }
                }
            }
        }
        cx.notify();
    }

    fn load(&mut self, input: Input, w: &mut Window, cx: &mut Context<Self>) {
        self.busy = true;
        self.message = "正在打开图片…".into();
        cx.spawn_in(w, async move |this, cx| {
            let result = cx
                .background_spawn(async move {
                    let pixels = match input {
                        Input::File(path) => etch_platform::open_image(&path),
                        #[cfg(target_os = "macos")]
                        Input::Bytes(data) => etch_platform::image_from_bytes(&data),
                        #[cfg(not(target_os = "macos"))]
                        Input::Clipboard => etch_platform::clipboard::read_image(),
                        Input::Poster => image::load_from_memory(POSTER)
                            .map(|im| im.into_rgba8())
                            .context("示例加载失败"),
                    }?;
                    Editor::new(pixels)
                })
                .await;
            let _ = this.update_in(cx, |app, w, cx| {
                app.busy = false;
                app.focus.focus(w, cx);
                match result {
                    Ok(editor) => {
                        if let Some(old) = &mut app.board {
                            old.invalidate(w);
                        }
                        app.library = false;
                        app.board = Some(Board::new(editor));
                        app.tool = Tool::Arrow;
                        app.message.clear();
                    }
                    Err(err) => app.message = err.to_string(),
                }
                cx.notify();
            });
        })
        .detach();
        cx.notify();
    }

    fn pin(&mut self, dpi: f32, cx: &mut Context<Self>) {
        let Some(b) = &self.board else { return };
        let scene = b.editor.scene().clone();
        let area = b.crop.unwrap_or_else(|| scene.full());
        let scale = (540. / area.w as f32).min(520. / area.h as f32).min(1.);
        let size = size(
            px((area.w as f32 * scale).max(384.)),
            px((area.h as f32 * scale + 46.).max(180.)),
        );
        let bounds = Bounds::centered(None, size, cx);
        let canvas_size = (f32::from(size.width), f32::from(size.height) - 46.);
        self.busy = true;
        self.message = "正在生成钉图…".into();
        cx.spawn(async move |weak, cx| {
            let result: Result<()> = async {
                let prepared = cx
                    .background_spawn(async move {
                        let editor = Editor::from_shared(scene.output(area)?)?;
                        Board::prepare_pin(editor, canvas_size, dpi)
                    })
                    .await?;
                cx.open_window(
                    WindowOptions {
                        app_id: Some("com.etch.screenshot.preview".into()),
                        kind: if cfg!(target_os = "windows") {
                            WindowKind::PopUp
                        } else if cfg!(target_os = "macos") {
                            WindowKind::Normal
                        } else {
                            WindowKind::Floating
                        },
                        window_bounds: Some(WindowBounds::Windowed(bounds)),
                        window_min_size: Some(gpui::size(px(384.), px(160.))),
                        ..Default::default()
                    },
                    move |w, cx| {
                        w.set_window_title("Etch · 钉图");
                        #[cfg(target_os = "macos")]
                        etch_platform::configure_pin(w);
                        cx.new(|cx| {
                            let mut app = Workbench::new(w, true, cx);
                            app.tool = Tool::Pan;
                            app.board = Some(Board::pin(prepared));
                            app
                        })
                    },
                )
                .await?;
                Ok(())
            }
            .await;
            let _ = weak.update(cx, |app, cx| {
                app.busy = false;
                app.message = if result.is_ok() {
                    "已创建独立钉图"
                } else {
                    "钉图失败，请尝试缩小选区"
                }
                .into();
                cx.notify();
            });
        })
        .detach();
    }

    fn export(&mut self, save: bool, cx: &mut Context<Self>) {
        let Some(b) = &self.board else { return };
        let scene = b.editor.scene().clone();
        let area = b.crop.unwrap_or_else(|| scene.full());
        let prefs = &cx.global::<Library>().0.current.settings;
        let archive = prefs.history;
        let directory = prefs.download.clone();
        let picker = save.then(|| {
            let home = std::env::home_dir().unwrap_or_else(|| PathBuf::from("."));
            let downloads = home.join("Downloads");
            let dir = directory
                .filter(|p| p.is_dir())
                .unwrap_or_else(|| if downloads.is_dir() { downloads } else { home });
            let stamp = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs();
            cx.prompt_for_new_path(&dir, Some(&format!("Etch-{stamp}.png")))
        });
        self.busy = true;
        self.message = if save {
            "正在保存…"
        } else {
            "正在复制…"
        }
        .into();
        cx.spawn(async move |this, cx| {
            let result: Result<Delivery> = async {
                let path = if let Some(picker) = picker {
                    let Some(mut path) = picker.await.context("无法选择保存位置")?? else {
                        return Ok(Delivery::Cancelled);
                    };
                    if path.extension().is_none() {
                        path.set_extension("png");
                    }
                    Some(path)
                } else {
                    None
                };
                let (delivery, pixels) = cx
                    .background_spawn(async move {
                        let pixels = scene.output(area)?;
                        let delivery = deliver(&pixels, path)?;
                        Ok::<_, anyhow::Error>((delivery, pixels))
                    })
                    .await?;
                if archive {
                    Library::archive(pixels, cx);
                }
                Ok(delivery)
            }
            .await;
            let _ = this.update(cx, |app, cx| {
                app.busy = false;
                app.message = match result {
                    Ok(Delivery::Saved) => {
                        if let Some(b) = &mut app.board {
                            b.mark_saved();
                        }
                        "PNG 已保存".into()
                    }
                    Ok(Delivery::Copied) => {
                        if let Some(overlay) = &app.overlay {
                            overlay.done(capture::Outcome::Copied(area));
                        }
                        format!("已复制  {} × {}", area.w, area.h)
                    }
                    Ok(Delivery::Cancelled) => String::new(),
                    Err(e) => e.to_string(),
                };
                cx.notify();
            });
        })
        .detach();
    }
}

enum Delivery {
    Saved,
    Copied,
    Cancelled,
}

fn deliver(image: &RgbaImage, path: Option<PathBuf>) -> Result<Delivery> {
    if let Some(path) = path {
        etch_platform::save_png(image, &path)?;
        Ok(Delivery::Saved)
    } else {
        etch_platform::copy_image(image)?;
        Ok(Delivery::Copied)
    }
}

fn open_home(cx: &mut App, file: Option<PathBuf>) -> Task<Result<WindowHandle<Workbench>>> {
    let bounds = Bounds::centered(None, size(px(1000.), px(690.)), cx);
    cx.open_window(
        WindowOptions {
            app_id: Some("com.etch.screenshot.preview".into()),
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            window_min_size: Some(size(px(660.), px(510.))),
            ..Default::default()
        },
        move |window, cx| {
            window.set_window_title("Etch");
            cx.new(|cx| {
                let mut app = Workbench::new(window, false, cx);
                if let Some(file) = file {
                    app.load(Input::File(file), window, cx);
                }
                app
            })
        },
    )
}

fn main() {
    let file = std::env::args_os().nth(1).map(PathBuf::from);
    gpui_platform::application()
        .with_quit_mode(QuitMode::LastWindowClosed)
        .run(move |cx| {
            cx.set_global(Artwork {
                mark: Arc::new(Image::from_bytes(ImageFormat::Png, MARK.to_vec())),
                poster: Arc::new(Image::from_bytes(ImageFormat::Png, POSTER.to_vec())),
            });
            #[cfg(all(target_os = "macos", feature = "soak"))]
            if file.as_deref() == Some(std::path::Path::new("--soak")) {
                soak::start(cx);
                return;
            }
            cx.set_global(Library(etch_platform::storage::load().unwrap_or_default()));
            let opened = open_home(cx, file);
            shortcuts::install(opened, cx);
        });
}
