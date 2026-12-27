use super::*;
use etch_platform::ocr::Layout;
use std::sync::atomic::{AtomicBool, Ordering};

// Queue before allocating a recognition buffer. Waiting tasks retain only
// the editor's shared snapshot and do not block the GPUI worker pool.
static OCR_SLOT: async_lock::Mutex<()> = async_lock::Mutex::new(());

#[derive(Default)]
pub(super) struct Reader {
    pub layout: Option<Layout>,
    cancel: Arc<AtomicBool>,
    pub failed: bool,
    task: Option<Task<()>>,
}
impl Drop for Reader {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Release);
    }
}
impl Workbench {
    pub(super) fn reader(&self) -> Option<&Reader> {
        self.board.as_ref()?.reader.as_ref()
    }
    pub(super) fn recognize(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        let Some(b) = &mut self.board else { return };
        b.selected = None;
        let scene = b.editor.scene().clone();
        let area = b.crop.unwrap_or_else(|| scene.full());
        let mut reader = Reader::default();
        let token = reader.cancel.clone();
        self.focus.focus(w, cx);
        self.message = "等待本机识别…".into();
        let task = cx.spawn(async move |weak, cx| {
            let permit = OCR_SLOT.lock().await;
            if token.load(Ordering::Acquire) {
                return;
            }
            let _ = weak.update(cx, |app, cx| {
                app.message = "正在本机识别 · Esc 取消".into();
                cx.notify();
            });
            // One delayed hint for cold model loading. The task is dropped
            // with the operation, including when the user presses Escape.
            let loading = token.clone();
            let view = weak.clone();
            let _hint = cx.spawn(async move |cx| {
                cx.background_executor().timer(Duration::from_secs(2)).await;
                let _ = view.update(cx, |app, cx| {
                    if app.reader().is_some_and(|r| {
                        Arc::ptr_eq(&loading, &r.cancel) && !r.failed && r.layout.is_none()
                    }) {
                        app.message = "仍在本机识别，首次加载可能较慢 · Esc 取消".into();
                        cx.notify();
                    }
                });
            });
            let check = token.clone();
            let result = cx
                .background_spawn(async move {
                    let _permit = permit;
                    let pixels = scene.recognition_input(area)?;
                    etch_platform::ocr::recognize(&pixels, area, &check)
                })
                .await;
            if token.load(Ordering::Acquire) {
                return;
            }
            let _ = weak.update(cx, |app, cx| {
                let Some(b) = app.board.as_mut() else { return };
                let Some(current) = b.reader.as_mut() else {
                    return;
                };
                if !Arc::ptr_eq(&token, &current.cancel) {
                    return;
                }
                match result {
                    Ok(layout) => {
                        current.layout = Some(layout);
                        app.message = "拖动选字 · 双击选词 · 单击选行 · ↑ ↓ 切换".into();
                    }
                    Err(e) => {
                        app.message = e.to_string();
                        current.failed = true;
                    }
                }
                cx.notify();
            });
        });
        reader.task = Some(task);
        b.reader = Some(reader);
        cx.notify();
    }
    pub(super) fn read_command(&mut self, cmd: Command, w: &mut Window, cx: &mut Context<Self>) {
        let Some(b) = self.board.as_mut() else { return };
        let Some(reader) = b.reader.as_mut() else {
            return;
        };
        if cmd == Command::Recognize && reader.failed {
            self.recognize(w, cx);
            return;
        }
        if cmd == Command::Cancel && self.draft.take().is_some() {
            self.message = "已取消校对".into();
        } else if matches!(cmd, Command::Cancel | Command::Close) {
            b.reader = None;
            self.message.clear();
        } else if let Some(layout) = &mut reader.layout {
            match cmd {
                Command::Full => layout.all(),
                Command::Cycle(back) => layout.step(!back),
                Command::Review => {
                    let text = layout.selected();
                    if text.chars().take(4001).count() > 4000 {
                        self.message = "请先拖选不超过 4000 字的内容".into();
                    } else {
                        let spec = LabelSpec {
                            tool: Tool::Text,
                            anchor: b.view.unproject(b.view.center()),
                            size: 18,
                            color: editing::ink(0),
                            tip: None,
                            text,
                        };
                        self.draft = Some(input::Draft::new(None, spec));
                        self.message.clear();
                        w.request_virtual_keyboard();
                    }
                }
                Command::CopyText | Command::FinishText => {
                    let text = self
                        .draft
                        .take()
                        .map_or_else(|| layout.selected(), |d| d.spec.text);
                    if !text.is_empty() {
                        cx.write_to_clipboard(ClipboardItem::new_string(text));
                        self.message = "已复制文字".into();
                    }
                }
                _ => {}
            }
        }
        self.focus.focus(w, cx);
        cx.notify();
    }
}
